;;; etaf-media-workbench-views.el --- Reusable watch HUD, topbar & stage views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Canonical retained-HUD transport deck (`etaf-media-watch-hud'), pure
;; fullscreen cinema top bar (`etaf-media-watch-topbar'), and video stage
;; (`etaf-media-watch-stage') shared across ETAF video applications.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-video)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)
(require 'etaf-media-workbench)

(defun etaf-media-watch--pal (palette key)
  "Read semantic color KEY from PALETTE plist with ETAF Theme fallbacks."
  (or (plist-get palette key)
      (pcase key
        (:panel (etaf-media--style-token :ui-panel-bg))
        (:chip (etaf-media--style-token :ui-panel-hover-bg))
        (:line (etaf-media--style-token :ui-panel-border))
        (:hover (etaf-media--style-token :ui-panel-hover-bg))
        (:ink (etaf-media--style-token :ui-fg))
        (:muted (etaf-media--style-token :ui-muted-fg))
        (:accent (etaf-media--style-token :ui-accent))
        (:accent-soft (etaf-media--style-token :ui-panel-hover-bg))
        (:accent-text (etaf-media--style-token :ui-accent))
        (_ (etaf-media--style-token :ui-fg)))))

(defun etaf-media-watch--ref-sym (prefix suffix)
  "Intern `PREFIX-SUFFIX' when PREFIX is non-nil, else nil."
  (when prefix
    (intern (format "%s-%s" prefix suffix))))

(cl-defun etaf-media-watch--hud-chip
    (palette &key label icon active soft accent-color help on-press ref id controls)
  "Build one de-boxed watch transport chip node."
  (let* ((fg (cond (active (etaf-media-watch--pal palette :accent-text))
                   (accent-color accent-color)
                   (t (etaf-media-watch--pal palette :muted))))
         (bg (cond (active (etaf-media-watch--pal palette :accent-soft))
                   (soft (etaf-media-watch--pal palette :chip))
                   (t nil)))
         (attrs (append
                 (list :height '(lh 1) :padding '((lh 0) (ch 1))
                       :flex-shrink 0 :role 'button :tab-index 0
                       :help-echo help :color fg :on-press on-press)
                 (when bg (list :background-color bg))
                 (when ref (list :ref ref))
                 (when id (list :id id))
                 (unless active
                   (list :pointer 'hand
                         :hover-style
                         (list :color (etaf-media-watch--pal palette :ink)
                               :background-color
                               (etaf-media-watch--pal palette :hover)))))))
    (etaf-node
     'box attrs
     (list (if icon
               (etaf-node 'etaf-media--icon
                          (list :name icon :set 'svg :size 0.85
                                :min-width 2 :color fg :controls controls)
                          nil)
             (etaf-node 'text nil (list (or label ""))))))))

(defun etaf-media-watch--hud-play-cluster
    (palette playing on-toggle on-prev on-next ref-prefix &optional controls)
  "Build the left prev/play/next control cluster for `etaf-media-watch-hud'."
  (let ((play-ref (etaf-media-watch--ref-sym ref-prefix "play"))
        (prev-ref (etaf-media-watch--ref-sym ref-prefix "prev"))
        (next-ref (etaf-media-watch--ref-sym ref-prefix "next"))
        (accent (etaf-media-watch--pal palette :accent)))
    (etaf-node
     'flex (list :height '(lh 1) :align-items 'center :flex-shrink 0
                 :gap '((lh 0) (ch 0)))
     (delq
      nil
      (list
       (when on-prev
         (etaf-media-watch--hud-chip
          palette :ref prev-ref :id (and prev-ref (symbol-name prev-ref))
          :icon 'previous :help "上一条 (P / <)" :on-press on-prev
          :controls controls))
       (etaf-node
        'box (append
              (list :width '(ch 3) :height '(lh 1) :flex-shrink 0
                    :role 'button :tab-index 0 :pointer 'hand
                    :background-color accent :color "#FFFFFF"
                    :font-weight 'bold :help-echo "播放 / 暂停 (SPC)"
                    :on-press on-toggle)
              (when play-ref
                (list :ref play-ref :id (symbol-name play-ref))))
        (list (etaf-node 'etaf-media--icon
                         (list :name (if playing 'pause 'play)
                               :set 'svg :size 0.85 :min-width 3
                               :color "#FFFFFF" :controls controls)
                         nil)))
       (when on-next
         (etaf-media-watch--hud-chip
          palette :ref next-ref :id (and next-ref (symbol-name next-ref))
          :icon 'next :help "下一条 (N / >)" :on-press on-next
          :controls controls)))))))

(defun etaf-media-watch--hud-volume-control
    (palette cols audio-on vol on-toggle-audio on-vol-delta vol-step ref-prefix)
  "Build the responsive volume stepper or mute chip for `etaf-media-watch-hud'."
  (let ((mute-ref (etaf-media-watch--ref-sym ref-prefix "mute"))
        (step (or vol-step 10))
        (ink (etaf-media-watch--pal palette :ink)))
    (cond
     ((< cols 44) nil)
     ((and (>= cols 88) on-vol-delta)
      (etaf-node
       'flex (list :height '(lh 1) :align-items 'center :flex-shrink 0
                   :background-color (etaf-media-watch--pal palette :chip))
       (list
        (etaf-media-watch--hud-chip
         palette :label "−" :help "降低音量 ([)"
         :on-press (lambda () (funcall on-vol-delta (- step))))
        (etaf-media-watch--hud-chip
         palette :ref mute-ref :id (and mute-ref (symbol-name mute-ref))
         :label (if audio-on (format "♪ %3d%%" vol) "× 静音")
         :active (not audio-on) :accent-color (when audio-on ink)
         :help "静音 (m) · 音量 [ / ]" :on-press on-toggle-audio)
        (etaf-media-watch--hud-chip
         palette :label "+" :help "提高音量 (])"
         :on-press (lambda () (funcall on-vol-delta step))))))
     (t
      (etaf-media-watch--hud-chip
       palette :ref mute-ref :id (and mute-ref (symbol-name mute-ref))
       :label (if audio-on (format "♪ %d%%" vol) "× 静音")
       :active (not audio-on) :accent-color (when audio-on ink)
       :help "静音 (m) · 音量 [ / ]" :on-press on-toggle-audio)))))

(defun etaf-media-watch--hud-right-cluster
    (palette cols audio-on spd cc-on on-toggle-audio on-cycle-speed
             on-toggle-cc extra-right ref-prefix)
  "Build right-side HUD pills (mini mute, extra slots, speed, CC)."
  (let ((mini (< cols 44))
        (mute-ref (etaf-media-watch--ref-sym ref-prefix "mute"))
        (spd-ref (etaf-media-watch--ref-sym ref-prefix "speed"))
        (cc-ref (etaf-media-watch--ref-sym ref-prefix "cc"))
        (ink (etaf-media-watch--pal palette :ink)))
    (delq
     nil
     (append
      (when (and mini on-toggle-audio)
        (list (etaf-media-watch--hud-chip
               palette :ref mute-ref :id (and mute-ref (symbol-name mute-ref))
               :label (if audio-on "♪" "×")
               :active (not audio-on) :accent-color (when audio-on ink)
               :help "静音 (m)" :on-press on-toggle-audio)))
      extra-right
      (when (and (not mini) on-cycle-speed)
        (list (etaf-media-watch--hud-chip
               palette :ref spd-ref :id (and spd-ref (symbol-name spd-ref))
               :label (format "%gx" spd) :active (/= spd 1)
               :help "切换倍速 (+ / - / .)" :on-press on-cycle-speed)))
      (when (and (not mini) on-toggle-cc)
        (list (etaf-media-watch--hud-chip
               palette :ref cc-ref :id (and cc-ref (symbol-name cc-ref))
               :label "CC" :active (and cc-on t)
               :help "开关字幕 (c)" :on-press on-toggle-cc)))))))

(defun etaf-media-watch--hud-resolve-state
    (watch playing buffering audio-on volume speed progress-ref
           time-ref time-text on-seek on-toggle on-toggle-audio
           on-vol-delta on-cycle-speed)
  "Resolve effective HUD state and callbacks from WATCH or explicit props."
  (let* ((w-play (and watch (etaf-value (etaf-media-watch-playing-ref watch))))
         (w-buf (and watch (etaf-value (etaf-media-watch-buffering-ref watch))))
         (w-aud (if watch (etaf-value (etaf-media-watch-audio-ref watch)) t))
         (w-vol (if watch (etaf-value (etaf-media-watch-volume-ref watch)) 100))
         (w-spd (if watch (etaf-value (etaf-media-watch-speed-ref watch)) 1))
         (eff-play (if (eq playing :auto) w-play (etaf-media--reactive-value playing)))
         (eff-buf (if (eq buffering :auto) w-buf (etaf-media--reactive-value buffering)))
         (eff-aud (if (eq audio-on :auto) w-aud (etaf-media--reactive-value audio-on)))
         (eff-vol (round (or (if (eq volume :auto) w-vol (etaf-media--reactive-value volume))
                             100)))
         (eff-spd (or (if (eq speed :auto) w-spd (etaf-media--reactive-value speed)) 1))
         (eff-prog (or progress-ref (and watch (etaf-media-watch-progress-ref watch)) 0.0))
         (eff-tref (or time-ref (and watch (etaf-media-watch-cinema-time-ref watch))
                       'etaf-watch-cinema-time))
         (eff-ttxt (or time-text (and watch (etaf-media-watch-cinema-time-text watch))
                       "00:00 / 00:00"))
         (eff-seek (or on-seek
                       (when watch
                         (lambda (pct)
                           (let ((dur (or (etaf-media-watch-live-duration watch) 0.0)))
                             (when (> dur 0)
                               (etaf-media-watch-seek watch (* dur (/ pct 100.0)))))))))
         (eff-tog (or on-toggle
                      (when watch (lambda () (etaf-media-watch-play-pause watch)))))
         (eff-aud-cb (or on-toggle-audio
                         (when watch (lambda () (etaf-media-watch-toggle-mute watch)))))
         (eff-vol-cb (or on-vol-delta
                         (when watch (lambda (d) (etaf-media-watch-set-volume watch d t)))))
         (eff-spd-cb (or on-cycle-speed
                         (when watch (lambda () (etaf-media-watch-set-speed watch 'cycle))))))
    (list :playing (and eff-play t) :buffering (and eff-buf t)
          :audio-on (and eff-aud t) :volume eff-vol :speed eff-spd
          :progress-ref eff-prog :time-ref eff-tref :time-text eff-ttxt
          :on-seek eff-seek :on-toggle eff-tog
          :on-toggle-audio eff-aud-cb :on-vol-delta eff-vol-cb
          :on-cycle-speed eff-spd-cb)))

(etaf-define-component etaf-media-watch-hud
    (&key watch (px-w 640) (cols 80) (rows 24) (cw 8) gap-mid palette
          (playing :auto) (buffering :auto) (audio-on :auto)
          (volume :auto) (speed :auto) cc-on (volume-step 10)
          progress-ref progress-fill-ref progress-id time-ref time-text
          on-seek on-toggle on-prev on-next
          on-toggle-audio on-vol-delta on-cycle-speed on-toggle-cc
          extra-right ref-prefix position left top width height controls)
  "Render a 4-tier responsive retained-HUD transport deck for video playback."
  :render
  (let* ((st (etaf-media-watch--hud-resolve-state
              watch playing buffering audio-on volume speed progress-ref
              time-ref time-text on-seek on-toggle on-toggle-audio
              on-vol-delta on-cycle-speed))
         (mini (< cols 44))
         (hpad-cols (if (< cols 52) 1 2))
         (ctrl-pad-cols (max 0 (1- hpad-cols)))
         (right-pad-cols (if mini ctrl-pad-cols hpad-cols))
         (has-mid (and gap-mid (>= rows 14)))
         (has-bot (>= rows 8))
         (trans-rows (+ 2 (if has-mid 1 0) (if has-bot 1 0)))
         (deck-ref (or (etaf-media-watch--ref-sym ref-prefix "deck") 'etaf-watch-deck))
         (tref (plist-get st :time-ref))
         (seek-row
          (etaf-node
           'box (list :width 'stretch :height '(lh 1)
                      :padding (list '(lh 0) (list 'ch hpad-cols)))
           (list
            (etaf-node
             'box (list :width (list 'px (max 60 (- px-w (* 2 hpad-cols cw))))
                        :height '(lh 1))
             (list (etaf-node 'etaf-media--scrubber
                              (list :min 0 :max 100 :bar-height 22
                                    :value (plist-get st :progress-ref)
                                    :fill-ref progress-fill-ref
                                    :ref (or progress-id
                                             (etaf-media-watch--ref-sym ref-prefix "progress")
                                             'etaf-watch-progress)
                                    :color (etaf-media-watch--pal palette :accent)
                                    :track-color (etaf-media-watch--pal palette :chip)
                                    :label "拖动或点击进度条跳转"
                                    :controls controls
                                    :on-commit (plist-get st :on-seek))
                              nil))))))
         (ctrl-row
          (etaf-node
           'flex
           (list :width 'stretch :height '(lh 1) :align-items 'center
                 :padding-left (list 'ch ctrl-pad-cols)
                 :padding-right (list 'ch right-pad-cols)
                 :gap (if mini '((lh 0) (ch 0)) '((lh 0) (ch 1))))
           (delq
            nil
            (append
             (list
              (etaf-media-watch--hud-play-cluster
               palette (plist-get st :playing)
               (plist-get st :on-toggle) on-prev on-next ref-prefix controls)
              (etaf-media-watch--hud-volume-control
               palette cols (plist-get st :audio-on) (plist-get st :volume)
               (plist-get st :on-toggle-audio) (plist-get st :on-vol-delta)
               volume-step ref-prefix)
              (etaf-node
               'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                          :height '(lh 1) :text-align 'center
                          :overflow 'hidden :wrap-mode 'none
                          :color (etaf-media-watch--pal
                                  palette (if (plist-get st :buffering) :accent :muted)))
               (list (etaf-node 'text (list :ref tref :id (symbol-name tref))
                                (list (plist-get st :time-text))))))
             (etaf-media-watch--hud-right-cluster
              palette cols (plist-get st :audio-on) (plist-get st :speed)
              (etaf-media--reactive-value cc-on)
              (plist-get st :on-toggle-audio) (plist-get st :on-cycle-speed)
              on-toggle-cc extra-right ref-prefix))))))
    (etaf-node
     'column
     (list :ref deck-ref
           :position (or position 'static) :left (or left '(px 0)) :top (or top '(lh 0))
           :width (or width 'stretch) :height (or height (list 'lh trans-rows))
           :item-gap '(lh 0)
           :background-color (etaf-media-watch--pal palette :panel)
           :border-top (etaf-media--style-border (etaf-media-watch--pal palette :line)))
     (delq nil
           (list seek-row
                 (when has-mid (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil))
                 ctrl-row
                 (when has-bot (etaf-node 'box (list :width 'stretch :height '(lh 1)) nil)))))))

(etaf-define-component etaf-media-watch-topbar
    (&key title badge meta (cols 80) fs-mode palette
          on-drawer on-toggle-frame on-toggle-pip on-exit
          (frame-key "F") (pip-key "v") (exit-help "退出全屏 (f / Esc)")
          ref-prefix position left top width height)
  "Render a 1-row pure fullscreen cinema top bar with aligned actions."
  :render
  (let* ((hpad-cols (if (< cols 52) 1 2))
         (frame-p (eq fs-mode 'frame))
         (ink (etaf-media-watch--pal palette :ink))
         (muted (etaf-media-watch--pal palette :muted))
         (accent (etaf-media-watch--pal palette :accent))
         (accent-soft (etaf-media-watch--pal palette :accent-soft))
         (accent-text (etaf-media-watch--pal palette :accent-text))
         (bar-ref (or (etaf-media-watch--ref-sym ref-prefix "topbar") 'etaf-watch-topbar))
         (drw-ref (etaf-media-watch--ref-sym ref-prefix "drawer"))
         (fr-ref (etaf-media-watch--ref-sym ref-prefix "frame-fs"))
         (pip-ref (etaf-media-watch--ref-sym ref-prefix "pip"))
         (exit-ref (etaf-media-watch--ref-sym ref-prefix "exit")))
    (etaf-node
     'flex
     (list :ref bar-ref
           :position (or position 'static) :left (or left '(px 0)) :top (or top '(lh 0))
           :width (or width 'stretch) :height (or height '(lh 1))
           :align-items 'center :gap '((lh 0) (ch 1))
           :padding (list '(lh 0) (list 'ch hpad-cols))
           :background-color (etaf-media-watch--pal palette :panel)
           :border-bottom (etaf-media--style-border (etaf-media-watch--pal palette :line)))
     (delq
      nil
      (list
       (etaf-node
        'box (list :flex-grow 1 :flex-basis '(ch 0) :min-width '(ch 0)
                   :height '(lh 1) :overflow 'hidden :wrap-mode 'none)
        (list
         (etaf-node
          'flex (list :width 'stretch :height '(lh 1) :align-items 'center
                      :gap '((lh 0) (ch 1)))
          (delq
           nil
           (list
            (etaf-node 'box (list :flex-shrink 1 :min-width '(ch 8) :height '(lh 1)
                                  :overflow 'hidden :wrap-mode 'none)
                       (list (etaf-node 'text (list :color ink :font-weight 'bold)
                                        (list (or title "")))))
            (when (and badge (>= cols 56))
              (etaf-node 'box (list :flex-shrink 0 :height '(lh 1)
                                    :padding '((lh 0) (ch 1))
                                    :background-color accent-soft :color accent-text)
                         (list (etaf-node 'text (list :font-weight 'bold)
                                          (list badge)))))
            (when (and meta (>= cols 108))
              (etaf-node 'box (list :flex-shrink 0 :height '(lh 1)
                                    :overflow 'hidden :wrap-mode 'none :color muted)
                         (list (etaf-node 'text nil (list meta))))))))))
       (when (and on-drawer (>= cols 68))
         (etaf-media-watch--hud-chip
          palette :ref drw-ref :label "侧栏 i" :soft t :accent-color ink
          :help "打开侧栏抽屉 (i)" :on-press on-drawer))
       (when (and on-toggle-frame (>= cols 76))
         (etaf-node
          'box (append
                (list :height '(lh 1) :padding '((lh 0) (ch 1)) :flex-shrink 0
                      :role 'button :tab-index 0 :pointer 'hand
                      :background-color (if frame-p accent-soft
                                          (etaf-media-watch--pal palette :chip))
                      :color (if frame-p accent-text ink)
                      :font-weight (if frame-p 'bold 'normal)
                      :hover-style (unless frame-p
                                     (list :color ink
                                           :background-color
                                           (etaf-media-watch--pal palette :hover)))
                      :help-echo (format "切换系统真全屏 (%s)" frame-key)
                      :on-press on-toggle-frame)
                (when fr-ref (list :ref fr-ref :id (symbol-name fr-ref))))
          (list (etaf-node 'text nil (list (format "真全屏 %s" frame-key))))))
       (when (and on-toggle-pip (>= cols 54))
         (etaf-media-watch--hud-chip
          palette :ref pip-ref :label "PiP" :soft t :accent-color ink
          :help (format "切换到悬浮画中画 (%s)" pip-key) :on-press on-toggle-pip))
       (when on-exit
         (etaf-node
          'box (append
                (list :height '(lh 1) :padding '((lh 0) (ch 1)) :flex-shrink 0
                      :role 'button :tab-index 0 :pointer 'hand
                      :background-color accent-soft :color accent-text
                      :font-weight 'bold
                      :hover-style (list :background-color accent :color "#FFFFFF")
                      :help-echo exit-help :on-press on-exit)
                (when exit-ref (list :ref exit-ref :id (symbol-name exit-ref))))
          (list (etaf-node 'text nil
                           (list (if (< cols 48) "↩" "↩ 退出")))))))))))

(etaf-define-component etaf-media-watch-stage
    (&key watch src handle aspect (stage-cols 80) (stage-rows 20) (cw 8) (lh 16)
          (mode 'image) (autoplay t) loop audio volume speed
          display-fps device-pixel-ratio (scrim-bg "#050608")
          subtitle-ref subtitle-text show-subtitle on-toggle overlay ref)
  "Render a centered dark cinema video stage with optional subtitle strip."
  :render
  (let* ((eff-handle (or handle (and watch (etaf-media-watch-handle watch))))
         (eff-audio (or audio (and watch (etaf-media-watch-audio-ref watch)) t))
         (eff-vol (or volume (and watch (etaf-media-watch-volume-ref watch))
                      etaf-video-audio-volume))
         (eff-spd (or speed (and watch (etaf-media-watch-speed-ref watch)) 1))
         (eff-toggle (or on-toggle
                         (when watch (lambda () (etaf-media-watch-play-pause watch)))))
         (eff-sub-ref (or subtitle-ref
                          (and watch (etaf-media-watch-subtitle-ref watch))
                          'etaf-watch-subtitle))
         (eff-sub-txt (or subtitle-text
                          (and watch (etaf-media-watch-subtitle-text watch))
                          ""))
         (canvas (etaf-media-watch-fit-canvas
                  (or aspect src) stage-cols stage-rows cw lh))
         (stage-node
          (etaf-node
           'flex
           (append
            (list :tab-index -1 :position 'relative :width 'stretch
                  :height (list 'lh stage-rows)
                  :align-items 'center :justify-content 'center
                  :background-color scrim-bg :overflow 'hidden
                  :on-press (unless overlay eff-toggle))
            (when ref (list :ref ref)))
           (cond
            (overlay (if (listp overlay) overlay (list overlay)))
            (src
             (list (etaf-node
                    'etaf-video
                    (list :src src :mode mode
                          :columns (car canvas) :rows (cdr canvas)
                          :handle eff-handle :audio eff-audio
                          :volume eff-vol :speed eff-spd
                          :loop loop :autoplay autoplay
                          :display-fps display-fps
                          :device-pixel-ratio device-pixel-ratio)
                    nil)))
            (t nil)))))
    (if show-subtitle
        (etaf-node
         'column (list :width 'stretch :item-gap '(lh 0))
         (list
          stage-node
          (etaf-node
           'box (list :width 'stretch :height '(lh 1) :padding '((lh 0) (ch 2))
                      :text-align 'center :overflow 'hidden :wrap-mode 'none
                      :background-color "#080A0F" :color "#F4F6FA")
           (list (etaf-node 'text (list :ref eff-sub-ref
                                        :id (symbol-name eff-sub-ref))
                            (list eff-sub-txt))))))
      stage-node)))

(provide 'etaf-media-workbench-views)
;;; etaf-media-workbench-views.el ends here
