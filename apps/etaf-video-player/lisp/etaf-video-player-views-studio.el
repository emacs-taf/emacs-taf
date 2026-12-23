;;; etaf-video-player-views-studio.el --- Right Studio Drawer views -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Pure presentation Components for `etaf-video-player''s collapsible right
;; Studio Drawer (Playback, Tracks, Video, and Media Info tabs).

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-media)
(require 'etaf-video-player-views)

(etaf-define-component etaf-video-player--view-fact-rows
    (&key rows)
  "Render (LABEL . VALUE) rows with trailing-aligned values."
  :view
  (flex :flex-direction 'column :width 'stretch :flex-shrink 0
    (flex :for (row rows) :key (car row) :height '(lh 1) :flex-shrink 0
          :align-items 'center :justify-content 'space-between
      (box :height '(lh 1) :flex-shrink 0
        (text :color (etaf-video-player-color :dim) (expr (car row))))
      (box :height '(lh 1) :text-align 'right :overflow 'hidden
        (text :color (etaf-video-player-color :ink) (expr (cdr row)))))))

(etaf-define-component etaf-video-player--view-section
    (&key icon title rows)
  "Render a titled group of fact rows."
  :view
  (flex :flex-direction 'column :width 'stretch :flex-shrink 0
    (flex :height '(lh 1) :flex-shrink 0 :align-items 'center :gap '((lh 0) (ch 1))
      (etaf-ui-icon :name icon :set 'svg :size 0.85 :min-width 2
                    :color (etaf-video-player-color :muted))
      (box :height '(lh 1) :font-weight 'bold
           :color (etaf-video-player-color :muted) (text (expr title))))
    (etaf-video-player--view-fact-rows :rows rows)))

(etaf-define-component etaf-video-player--view-speed-grid
    (&key speed-ref on-set-speed)
  "Render a two-row interactive playback speed grid in its own leaf scope."
  :render
  (let ((cur (etaf-video-player--view-value speed-ref)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-shrink 0 :gap '((lh 0) (ch 0))
       (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
         (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
           (text "播放倍速"))
         (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :accent-text)
           (text (expr (format "%gx" cur)))))
       (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
         (etaf-video-player--pill
          :for (sp '(0.5 0.75 1 1.25)) :key (format "spd-%g" sp)
          :label (format "%gx" sp) :active (= cur sp)
          :tone (if (= cur sp) 'solid 'surface)
          :help (format "设为 %gx 倍速" sp)
          :on-press (lambda () (funcall on-set-speed sp))))
       (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
         (etaf-video-player--pill
          :for (sp '(1.5 2 3)) :key (format "spd-%g" sp)
          :label (format "%gx" sp) :active (= cur sp)
          :tone (if (= cur sp) 'solid 'surface)
          :help (format "设为 %gx 倍速" sp)
          :on-press (lambda () (funcall on-set-speed sp)))
         (etaf-video-player--pill
          :label "重置" :tone 'ghost :active (= cur 1)
          :help "恢复原速 1x (Backspace)" :on-press (lambda () (funcall on-set-speed 1))))))))

(etaf-define-component etaf-video-player--view-ab-panel
    (&key ab-ref on-set-a on-set-b on-clear)
  "Render interactive A-B loop controls in a leaf scope."
  :render
  (let* ((ab (etaf-video-player--view-value ab-ref))
         (a (car ab))
         (b (cdr ab))
         (active (and a b))
         (status (cond ((and a b) (format "%s–%s"
                                          (etaf-video-player--fmt-clock a)
                                          (etaf-video-player--fmt-clock b)))
                       (a (format "A %s…" (etaf-video-player--fmt-clock a)))
                       (t "未设置"))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :flex-shrink 0
       (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
         (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
           (text "A-B 循环"))
         (box :height '(lh 1) :padding '((lh 0) (ch 1))
              :background-color (etaf-video-player-color (if (or a b) :warn-bg :panel3))
              :color (etaf-video-player-color (if (or a b) :warn :dim))
              :font-weight (if active 'bold 'normal)
           (text (expr status))))
       (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
         (etaf-video-player--pill
          :ref 'video-ab-a :label "设 A" :tone (if a 'warn 'surface)
          :help "将当前位置设为 A 点 (A)" :on-press on-set-a)
         (etaf-video-player--pill
          :ref 'video-ab-b :label "设 B" :tone (if b 'warn 'surface)
          :help "将当前位置设为 B 点并循环 (B)" :on-press on-set-b)
         (etaf-video-player--pill
          :ref 'video-ab-clear :label "清除" :tone 'ghost :active (not (or a b))
          :help "清除 A-B 循环" :on-press on-clear))))))

(etaf-define-component etaf-video-player--view-playback-tab
    (&key speed-ref ab-ref stop-after-ref media-ref engine-ref spec columns rows
          on-set-speed on-set-a on-set-b on-clear-ab
          on-toggle-stop-after on-step-back on-step-fwd on-screenshot on-copy-time)
  "Render the Playback Controls tab inside the right Studio drawer."
  :render
  (let* ((stop-after (etaf-video-player--view-value stop-after-ref))
         (engine (or (etaf-video-player--view-value engine-ref) 'ffmpeg))
         (info (etaf-video-player--view-value media-ref))
         (w (or (plist-get info :width) (plist-get spec :width)))
         (h (or (plist-get info :height) (plist-get spec :height)))
         (fps (or (plist-get info :fps) (plist-get spec :fps)))
         (vcodec (or (plist-get info :video-codec) "—"))
         (br (etaf-video-player-media-format-bitrate (plist-get info :bitrate)))
         (rows-list
          (list (cons "引擎" (if (eq engine 'mpv) "libmpv" "ffmpeg"))
                (cons "视频" (if (and w h)
                               (if (numberp fps)
                                   (format "%d×%d · %d fps" (round w) (round h) (round fps))
                                 (format "%d × %d" (round w) (round h)))
                             "未知"))
                (cons "编码" (if (equal br "—") vcodec (format "%s · %s" vcodec br)))
                (cons "画布" (format "%d × %d 格" columns rows)))))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :padding '((lh 1) (ch 1))
       (etaf-video-player--view-speed-grid
        :speed-ref speed-ref :on-set-speed on-set-speed)
       (etaf-ui-divider)
       (etaf-video-player--view-ab-panel
        :ab-ref ab-ref :on-set-a on-set-a :on-set-b on-set-b :on-clear on-clear-ab)
       (etaf-ui-divider)
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
         (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
           (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
             (text "精细步进与策略"))
           (etaf-video-player--pill
            :ref 'video-stop-after
            :label (if stop-after "播完暂停" "连续播")
            :selected stop-after :tone (if stop-after 'warn 'surface)
            :help "切换播完当前视频后自动暂停" :on-press on-toggle-stop-after))
         (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
           (etaf-video-player--pill :ref 'video-step-back :label "← 上一帧 ," :tone 'surface
                                    :help "暂停并单帧回退 (,)" :on-press on-step-back)
           (etaf-video-player--pill :ref 'video-step-fwd :label "下一帧 . →" :tone 'surface
                                    :help "暂停并单帧前进 (. / n)" :on-press on-step-fwd))
         (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
           (etaf-video-player--pill :label "保存截图 S" :tone 'surface
                                    :help "保存当前画面 PNG (S)" :on-press on-screenshot)
           (etaf-video-player--pill :label "复制时间 y" :tone 'surface
                                    :help "复制当前时间戳到剪贴板 (y)" :on-press on-copy-time)))
       (etaf-ui-divider)
       (etaf-video-player--view-section :icon 'info :title "媒体速览" :rows rows-list)))))

(defun etaf-video-player--track-label (tr)
  "Format a concise display label for parsed audio/subtitle track plist TR."
  (let* ((id (plist-get tr :id))
         (lang (plist-get tr :lang))
         (title (plist-get tr :title))
         (codec (plist-get tr :codec))
         (ext (plist-get tr :external))
         (tag (cond (ext "外挂") (codec (upcase codec))))
         (parts (delq nil (list (and id (format "#%d" id))
                                (and lang (not (string-empty-p lang)) (upcase lang))
                                (and title (not (string-empty-p title)) title)
                                (and tag (not title) tag)))))
    (if parts (mapconcat #'identity parts " · ") "默认轨")))

(etaf-define-component etaf-video-player--view-track-list
    (&key tracks prefix help on-select)
  "Render selectable audio or subtitle track rows."
  :view
  (flex :flex-direction 'column :width 'stretch
    (flex :for (tr tracks) :key (format "%s-%S" prefix (plist-get tr :id))
          :width 'stretch :height '(lh 1) :align-items 'center
          :justify-content 'space-between :padding '((lh 0) (ch 1))
          :role 'button :tab-index 0
          :aria-selected (and (plist-get tr :selected) t)
          :pointer (unless (plist-get tr :selected) 'hand)
          :background-color (etaf-video-player-color
                             (if (plist-get tr :selected) :accent-soft :bg))
          :color (etaf-video-player-color
                  (if (plist-get tr :selected) :accent-text :ink))
          :font-weight (if (plist-get tr :selected) 'bold 'normal)
          :hover-style (unless (plist-get tr :selected)
                         (list :color (etaf-video-player-color :accent-text)))
          :help-echo help
          :on-press (lambda () (funcall on-select (plist-get tr :id)))
      (box :height '(lh 1) :flex-grow 1 :min-width '(ch 0) :overflow 'hidden
        (text (expr (etaf-video-player--track-label tr))))
      (box :if (plist-get tr :selected) :height '(lh 1) :flex-shrink 0
        (text "✓")))))

(etaf-define-component etaf-video-player--view-tracks-sub-tuning
    (&key mpv-p stracks sec-sid sub-off sub-scale
          on-select-secondary-sub on-shift-sub on-reset-sub on-scale-sub)
  "Render secondary bilingual subtitle picker and subtitle offset/scale controls."
  :view
  (flex :flex-direction 'column :width 'stretch :flex-shrink 0
    (flex :if mpv-p :flex-direction 'column :width 'stretch :flex-shrink 0
      (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
        (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
          (text "次字幕（双语）"))
        (etaf-video-player--pill :label "关闭" :tone 'ghost :active (null sec-sid)
                                 :help "关闭双语次字幕"
                                 :on-press (lambda () (funcall on-select-secondary-sub nil))))
      (flex :if (>= (length stracks) 2) :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
        (etaf-video-player--pill
         :for (tr (seq-take stracks 4)) :key (format "sec-%S" (plist-get tr :id))
         :label (or (and (plist-get tr :lang) (upcase (plist-get tr :lang)))
                    (format "#%d" (plist-get tr :id)))
         :active (eql sec-sid (plist-get tr :id))
         :tone (if (eql sec-sid (plist-get tr :id)) 'accent 'surface)
         :help "设为双语次字幕轨"
         :on-press (lambda () (funcall on-select-secondary-sub (plist-get tr :id)))))
      (box :if (< (length stracks) 2) :height '(lh 1) :color (etaf-video-player-color :dim)
        (text "有 2 条以上字幕时可开启双语")))
    (etaf-ui-divider)
    (flex :height '(lh 1) :flex-shrink 0 :align-items 'center :justify-content 'space-between
      (box :height '(lh 1) :color (etaf-video-player-color :dim) (text "字幕偏移"))
      (flex :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
        (etaf-video-player--pill :label "-0.5" :tone 'surface :help "字幕延迟 0.5 秒 (x)"
                                 :on-press (lambda () (funcall on-shift-sub -0.5)))
        (box :height '(lh 1) :color (etaf-video-player-color :ink)
          (text (expr (format "%+.1fs" sub-off))))
        (etaf-video-player--pill :label "+0.5" :tone 'surface :help "字幕提前 0.5 秒 (z)"
                                 :on-press (lambda () (funcall on-shift-sub 0.5)))
        (etaf-video-player--pill :label "0" :tone 'ghost :active (= sub-off 0.0)
                                 :help "重置字幕偏移" :on-press on-reset-sub)))
    (flex :if mpv-p :height '(lh 1) :flex-shrink 0 :align-items 'center
          :justify-content 'space-between
      (box :height '(lh 1) :color (etaf-video-player-color :dim) (text "字幕字号"))
      (flex :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
        (etaf-video-player--pill :label "A-" :tone 'surface :help "缩小字幕"
                                 :on-press (lambda () (funcall on-scale-sub -0.1)))
        (box :height '(lh 1) :color (etaf-video-player-color :ink)
          (text (expr (format "%.1fx" sub-scale))))
        (etaf-video-player--pill :label "A+" :tone 'surface :help "放大字幕"
                                 :on-press (lambda () (funcall on-scale-sub 0.1)))))))

(etaf-define-component etaf-video-player--view-tracks-tab
    (&key engine-ref tracks-ref audio-delay-ref
          subtitle-on-ref subtitle-file-ref subtitle-tracks-ref
          subtitle-offset-ref subtitle-scale-ref secondary-sid-ref
          on-select-audio on-shift-audio-delay on-reset-audio-delay
          on-toggle-sub on-select-sub on-select-secondary-sub
          on-load-sub on-shift-sub on-reset-sub on-scale-sub)
  "Render multi-audio, embedded/external subtitle and bilingual controls."
  :render
  (let* ((engine (or (etaf-video-player--view-value engine-ref) 'ffmpeg))
         (mpv-p (eq engine 'mpv))
         (tracks (etaf-video-player--view-value tracks-ref))
         (atracks (cl-remove-if-not (lambda (x) (eq (plist-get x :type) 'audio)) tracks))
         (stracks (cl-remove-if-not (lambda (x) (eq (plist-get x :type) 'sub)) tracks))
         (adelay (or (etaf-video-player--view-value audio-delay-ref) 0.0))
         (sub-on (etaf-video-player--view-value subtitle-on-ref))
         (sub-file (etaf-video-player--view-value subtitle-file-ref))
         (ext-subs (etaf-video-player--view-value subtitle-tracks-ref))
         (sub-off (or (etaf-video-player--view-value subtitle-offset-ref) 0.0))
         (sub-scale (or (etaf-video-player--view-value subtitle-scale-ref) 1.0))
         (sec-sid (etaf-video-player--view-value secondary-sid-ref)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :padding '((lh 1) (ch 1))
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
         (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
           (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
             (text "音频轨道 (v)"))
           (box :height '(lh 1) :color (etaf-video-player-color :dim)
             (text (expr (format "%d 轨" (length atracks))))))
         (etaf-video-player--view-track-list
          :if (and mpv-p atracks) :tracks atracks :prefix "aud"
          :help "切换到此音轨" :on-select on-select-audio)
         (box :if (not (and mpv-p atracks)) :height '(lh 1) :color (etaf-video-player-color :dim)
           (text (expr (if mpv-p "无可选音轨" "多音轨需 libmpv 引擎"))))
         (flex :if mpv-p :height '(lh 1) :flex-shrink 0 :align-items 'center
               :justify-content 'space-between
           (box :height '(lh 1) :color (etaf-video-player-color :dim) (text "音画延迟"))
           (flex :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
             (etaf-video-player--pill :label "-0.1" :tone 'surface :help "音频提前 100ms"
                                      :on-press (lambda () (funcall on-shift-audio-delay -0.1)))
             (box :height '(lh 1) :color (etaf-video-player-color :ink)
               (text (expr (format "%+.1fs" adelay))))
             (etaf-video-player--pill :label "+0.1" :tone 'surface :help "音频延迟 100ms"
                                      :on-press (lambda () (funcall on-shift-audio-delay 0.1)))
             (etaf-video-player--pill :label "0" :tone 'ghost :active (= adelay 0.0)
                                      :help "重置音频延迟" :on-press on-reset-audio-delay))))
       (etaf-ui-divider)
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
         (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
           (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
             (text "主字幕轨 (V)"))
           (flex :height '(lh 1) :gap '((lh 0) (ch 1))
             (etaf-video-player--pill :ref 'video-sub-toggle :label (if sub-on "已开" "已关")
                                      :tone (if sub-on 'ok 'surface) :help "开关字幕 (c)"
                                      :on-press on-toggle-sub)
             (etaf-video-player--pill :ref 'video-sub-load :label "+加载" :tone 'surface
                                      :help "加载外部 .srt/.vtt/.ass 字幕" :on-press on-load-sub)))
         (etaf-video-player--view-track-list
          :if (and mpv-p stracks) :tracks stracks :prefix "sub"
          :help "设为主字幕轨" :on-select on-select-sub)
         (flex :if (and (not mpv-p) (or sub-file ext-subs)) :flex-direction 'column :width 'stretch
           (box :height '(lh 1) :overflow 'hidden :padding '((lh 0) (ch 1))
                :background-color (etaf-video-player-color :bg)
                :color (etaf-video-player-color (if sub-file :ink :dim))
             (text (expr (if sub-file (file-name-nondirectory sub-file)
                           (format "%d 个外挂字幕" (length ext-subs)))))))
         (box :if (and (null stracks) (null sub-file) (null ext-subs))
              :height '(lh 1) :color (etaf-video-player-color :dim)
           (text "未检测到内嵌或外挂字幕")))
       (etaf-ui-divider :if mpv-p)
       (etaf-video-player--view-tracks-sub-tuning
        :mpv-p mpv-p :stracks stracks :sec-sid sec-sid
        :sub-off sub-off :sub-scale sub-scale
        :on-select-secondary-sub on-select-secondary-sub
        :on-shift-sub on-shift-sub :on-reset-sub on-reset-sub
        :on-scale-sub on-scale-sub)))))

(etaf-define-component etaf-video-player--view-eq-section
    (&key mpv-p bright cont sat on-adjust-eq on-reset-video)
  "Render color equalizer controls for libmpv."
  :view
  (flex :flex-direction 'column :width 'stretch :flex-shrink 0
    (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between :align-items 'center
      (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
        (text "色彩均衡"))
      (etaf-video-player--pill :if mpv-p :label "重置画面" :tone 'ghost
                               :help "恢复默认比例、角度与色彩" :on-press on-reset-video))
    (flex :if mpv-p :flex-direction 'column :width 'stretch
      (flex :for (row (list (list 'brightness "亮度" bright)
                            (list 'contrast "对比度" cont)
                            (list 'saturation "饱和度" sat)))
            :key (symbol-name (car row))
            :height '(lh 1) :flex-shrink 0 :align-items 'center :justify-content 'space-between
        (box :height '(lh 1) :color (etaf-video-player-color :dim)
          (text (expr (nth 1 row))))
        (flex :height '(lh 1) :gap '((lh 0) (ch 1)) :align-items 'center
          (etaf-video-player--pill :label "−" :tone 'surface :help "降低 5"
                                   :on-press (lambda () (funcall on-adjust-eq (car row) -5)))
          (box :width '(ch 4) :height '(lh 1) :text-align 'center
               :color (etaf-video-player-color :ink)
            (text (expr (format "%+d" (nth 2 row)))))
          (etaf-video-player--pill :label "+" :tone 'surface :help "提高 5"
                                   :on-press (lambda () (funcall on-adjust-eq (car row) 5))))))
    (box :if (not mpv-p) :height '(lh 1) :color (etaf-video-player-color :dim)
      (text "亮度/对比度/饱和度需 libmpv"))))

(etaf-define-component etaf-video-player--view-video-tab
    (&key engine-ref mode columns rows
          aspect-ref rotate-ref mirror-ref deint-ref
          brightness-ref contrast-ref saturation-ref
          on-set-aspect on-set-rotate on-toggle-mirror on-toggle-deint
          on-adjust-eq on-reset-video on-set-mode on-fit)
  "Render IINA-grade video geometry, transform, color equalizer and canvas tab."
  :render
  (let* ((engine (or (etaf-video-player--view-value engine-ref) 'ffmpeg))
         (mpv-p (eq engine 'mpv))
         (aspect (or (etaf-video-player--view-value aspect-ref) 'auto))
         (rot (or (etaf-video-player--view-value rotate-ref) 0))
         (mirror (etaf-video-player--view-value mirror-ref))
         (deint (etaf-video-player--view-value deint-ref))
         (bright (or (etaf-video-player--view-value brightness-ref) 0))
         (cont (or (etaf-video-player--view-value contrast-ref) 0))
         (sat (or (etaf-video-player--view-value saturation-ref) 0)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :padding '((lh 1) (ch 1))
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
         (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
           (text "画面比例"))
         (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
           (etaf-video-player--pill
            :for (opt '((auto . "自动") ("16:9" . "16:9") ("4:3" . "4:3") ("2.39:1" . "2.39")))
            :key (format "asp-%s" (car opt))
            :label (cdr opt) :active (equal aspect (car opt))
            :tone (if (equal aspect (car opt)) 'solid 'surface)
            :help (format "画面比例：%s" (cdr opt))
            :on-press (lambda () (funcall on-set-aspect (car opt))))))
       (etaf-ui-divider)
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
         (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between
           (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
             (text "旋转与翻转 (R)"))
           (box :if (not mpv-p) :height '(lh 1) :color (etaf-video-player-color :dim)
             (text "需 libmpv")))
         (flex :if mpv-p :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
           (etaf-video-player--pill
            :for (deg '(0 90 180 270)) :key (format "rot-%d" deg)
            :label (format "%d°" deg) :active (= rot deg)
            :tone (if (= rot deg) 'solid 'surface)
            :help (format "旋转画面 %d°" deg)
            :on-press (lambda () (funcall on-set-rotate deg))))
         (flex :if mpv-p :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
           (etaf-video-player--pill :label "水平镜像" :selected mirror
                                    :tone (if mirror 'accent 'surface)
                                    :help "开关画面水平镜像" :on-press on-toggle-mirror)
           (etaf-video-player--pill :label "去隔行" :selected deint
                                    :tone (if deint 'accent 'surface)
                                    :help "开关反交错去隔行" :on-press on-toggle-deint)))
       (etaf-ui-divider)
       (etaf-video-player--view-eq-section
        :mpv-p mpv-p :bright bright :cont cont :sat sat
        :on-adjust-eq on-adjust-eq :on-reset-video on-reset-video)
       (etaf-ui-divider)
       (flex :flex-direction 'column :width 'stretch :flex-shrink 0
         (flex :height '(lh 1) :flex-shrink 0 :justify-content 'space-between
           (box :height '(lh 1) :font-weight 'bold :color (etaf-video-player-color :muted)
             (text "渲染画布"))
           (box :height '(lh 1) :color (etaf-video-player-color :dim)
             (text (expr (format "%d × %d" columns rows)))))
         (flex :height '(lh 1) :flex-shrink 0 :gap '((lh 0) (ch 1))
           (etaf-video-player--pill :label "图像" :active (eq mode 'image)
                                    :tone (if (eq mode 'image) 'solid 'surface)
                                    :help "切换图像渲染"
                                    :on-press (lambda () (funcall on-set-mode 'image)))
           (etaf-video-player--pill :label "字符" :active (eq mode 'ascii)
                                    :tone (if (eq mode 'ascii) 'solid 'surface)
                                    :help "切换字符渲染"
                                    :on-press (lambda () (funcall on-set-mode 'ascii)))
           (etaf-video-player--pill :label "彩块" :active (eq mode 'color)
                                    :tone (if (eq mode 'color) 'solid 'surface)
                                    :help "切换彩色半块渲染"
                                    :on-press (lambda () (funcall on-set-mode 'color)))
           (etaf-video-player--pill :label "适配 F" :tone 'surface
                                    :help "画布自动适配窗口 (F)" :on-press on-fit)))))))

(etaf-define-component etaf-video-player--view-media-info-tab
    (&key title source spec index count media-ref engine-ref hwdec-ref canvas)
  "Render full video/audio stream, hardware decoder and canvas telemetry."
  :render
  (let* ((info (etaf-video-player--view-value media-ref))
         (engine (or (etaf-video-player--view-value engine-ref) 'ffmpeg))
         (hwdec (etaf-video-player--view-value hwdec-ref))
         (w (or (plist-get info :width) (plist-get spec :width)))
         (h (or (plist-get info :height) (plist-get spec :height)))
         (fps (or (plist-get info :fps) (plist-get spec :fps)))
         (vcodec (or (plist-get info :video-codec) "探测中…"))
         (vprof (plist-get info :video-profile))
         (pix (plist-get info :pix-fmt))
         (cspace (plist-get info :color-space))
         (video-rows
          (list (cons "编解码" (if vprof (format "%s (%s)" vcodec vprof) vcodec))
                (cons "硬解" (cond ((and (stringp hwdec) (not (string-empty-p hwdec))
                                         (not (equal hwdec "no")))
                                    hwdec)
                                   ((eq engine 'mpv) "软件解码")
                                   (t "ffmpeg 管线")))
                (cons "分辨率" (if (and w h) (format "%d × %d" (round w) (round h)) "未知"))
                (cons "宽高比" (or (plist-get info :aspect-label) "—"))
                (cons "源帧率" (if (numberp fps) (format "%.2f fps" fps) "—"))
                (cons "总码率" (etaf-video-player-media-format-bitrate (plist-get info :bitrate)))
                (cons "像素" (cond ((and pix cspace) (format "%s · %s" pix cspace))
                                 (pix pix)
                                 (t "—")))))
         (acodec (plist-get info :audio-codec))
         (arate (plist-get info :audio-sample-rate))
         (audio-rows
          (if acodec
              (list (cons "编解码" acodec)
                    (cons "声道" (or (plist-get info :audio-channel-layout)
                                   (and (plist-get info :audio-channels)
                                        (format "%d ch" (round (plist-get info :audio-channels))))
                                   "—"))
                    (cons "采样率" (if (numberp arate) (format "%.1f kHz" (/ (float arate) 1000.0)) "—"))
                    (cons "码率" (etaf-video-player-media-format-bitrate (plist-get info :audio-bitrate))))
            (list (cons "状态" (if (plist-get spec :audio) "有音轨" "无音轨")))))
         (fmt-name (plist-get info :format-name))
         (size-str (etaf-video-player-media-format-bytes (plist-get info :size)))
         (file-rows
          (append (list (cons "引擎" (if (eq engine 'mpv) "libmpv" "ffmpeg"))
                        (cons "时长" (etaf-video-player--fmt-clock (plist-get spec :duration)))
                        (cons "封装" (if fmt-name (format "%s · %s" fmt-name size-str) size-str))
                        (cons "播放位置" (format "%d / %d" (1+ index) count)))
                  canvas)))
    (etaf-view
     (flex :flex-direction 'column :width 'stretch :padding '((lh 1) (ch 1))
       (box :height '(lh 1) :flex-shrink 0 :overflow 'hidden :font-weight 'bold
         (text (expr title)))
       (box :height '(lh 1) :flex-shrink 0 :overflow 'hidden
            :color (etaf-video-player-color :dim) (text (expr source)))
       (etaf-ui-divider)
       (etaf-video-player--view-section :icon 'video :title "视频流" :rows video-rows)
       (etaf-ui-divider)
       (etaf-video-player--view-section :icon 'music :title "音频流" :rows audio-rows)
       (etaf-ui-divider)
       (etaf-video-player--view-section :icon 'image :title "文件与画布" :rows file-rows)))))

(etaf-define-component etaf-video-player--view-right-drawer
    (&key right-tab-ref title source spec index count media-ref engine-ref hwdec-ref canvas
          columns rows mode speed-ref ab-ref stop-after-ref
          tracks-ref audio-delay-ref
          subtitle-on-ref subtitle-file-ref subtitle-tracks-ref
          subtitle-offset-ref subtitle-scale-ref secondary-sid-ref
          aspect-ref rotate-ref mirror-ref deint-ref
          brightness-ref contrast-ref saturation-ref
          on-select-tab on-set-speed on-set-a on-set-b on-clear-ab
          on-toggle-stop-after on-step-back on-step-fwd on-screenshot on-copy-time
          on-select-audio on-shift-audio-delay on-reset-audio-delay
          on-toggle-sub on-select-sub on-select-secondary-sub
          on-load-sub on-shift-sub on-reset-sub on-scale-sub
          on-set-aspect on-set-rotate on-toggle-mirror on-toggle-deint
          on-adjust-eq on-reset-video on-set-mode on-fit
          position left top width height)
  "Render the collapsible right Studio Drawer (Playback / Tracks / Video / Info)."
  :render
  (let* ((tab (or (etaf-video-player--view-value right-tab-ref) 'controls))
         (total-rows (if (and (consp height) (eq (car height) 'lh)) (cadr height) 24))
         (body-rows (max 0 (- total-rows 2))))
    (etaf-view
     (flex :position (or position 'static) :left (or left '(px 0)) :top (or top '(lh 0))
           :width (or width (list 'ch etaf-video-player--aside-cols))
           :height (or height 'stretch)
           :flex-direction 'column :overflow 'hidden
           :region '(:id inspector :label "控制与信息" :key "r" :direct t
                         :enter video-tab-controls)
           :background-color (etaf-video-player-color :surface)
           :border-left (etaf-video-player--border (etaf-video-player-color :line))
       (flex :height '(lh 2) :flex-shrink 0 :align-items 'center
             :border-bottom (etaf-video-player--border (etaf-video-player-color :line))
         (etaf-video-player--tab-item
          :ref 'video-tab-controls :label "播放"
          :active (eq tab 'controls) :help "倍速、A-B 循环与步进策略"
          :on-press (lambda () (funcall on-select-tab 'controls)))
         (etaf-video-player--tab-item
          :ref 'video-tab-tracks :label "轨道"
          :active (eq tab 'tracks) :help "多音轨、内嵌/外挂与双语字幕"
          :on-press (lambda () (funcall on-select-tab 'tracks)))
         (etaf-video-player--tab-item
          :ref 'video-tab-video :label "画面"
          :active (eq tab 'video) :help "比例、旋转、镜像、色彩均衡与渲染"
          :on-press (lambda () (funcall on-select-tab 'video)))
         (etaf-video-player--tab-item
          :ref 'video-tab-info :label "信息"
          :active (eq tab 'info) :help "编码、硬件解码与画布参数"
          :on-press (lambda () (funcall on-select-tab 'info))))
       (box :if (> body-rows 0) :ref 'video-right-scroll
            :width 'stretch :height (list 'lh body-rows) :overflow 'scroll
         (etaf-video-player--view-playback-tab
          :if (eq tab 'controls)
          :speed-ref speed-ref :ab-ref ab-ref :stop-after-ref stop-after-ref
          :media-ref media-ref :engine-ref engine-ref :spec spec
          :columns columns :rows rows
          :on-set-speed on-set-speed :on-set-a on-set-a :on-set-b on-set-b
          :on-clear-ab on-clear-ab :on-toggle-stop-after on-toggle-stop-after
          :on-step-back on-step-back :on-step-fwd on-step-fwd
          :on-screenshot on-screenshot :on-copy-time on-copy-time)
         (etaf-video-player--view-tracks-tab
          :if (eq tab 'tracks)
          :engine-ref engine-ref :tracks-ref tracks-ref
          :audio-delay-ref audio-delay-ref
          :subtitle-on-ref subtitle-on-ref :subtitle-file-ref subtitle-file-ref
          :subtitle-tracks-ref subtitle-tracks-ref
          :subtitle-offset-ref subtitle-offset-ref
          :subtitle-scale-ref subtitle-scale-ref
          :secondary-sid-ref secondary-sid-ref
          :on-select-audio on-select-audio
          :on-shift-audio-delay on-shift-audio-delay
          :on-reset-audio-delay on-reset-audio-delay
          :on-toggle-sub on-toggle-sub :on-select-sub on-select-sub
          :on-select-secondary-sub on-select-secondary-sub
          :on-load-sub on-load-sub :on-shift-sub on-shift-sub
          :on-reset-sub on-reset-sub :on-scale-sub on-scale-sub)
         (etaf-video-player--view-video-tab
          :if (eq tab 'video)
          :engine-ref engine-ref :mode mode :columns columns :rows rows
          :aspect-ref aspect-ref :rotate-ref rotate-ref
          :mirror-ref mirror-ref :deint-ref deint-ref
          :brightness-ref brightness-ref :contrast-ref contrast-ref
          :saturation-ref saturation-ref
          :on-set-aspect on-set-aspect :on-set-rotate on-set-rotate
          :on-toggle-mirror on-toggle-mirror :on-toggle-deint on-toggle-deint
          :on-adjust-eq on-adjust-eq :on-reset-video on-reset-video
          :on-set-mode on-set-mode :on-fit on-fit)
         (etaf-video-player--view-media-info-tab
          :if (eq tab 'info)
          :title title :source source :spec spec :index index :count count
          :media-ref media-ref :engine-ref engine-ref :hwdec-ref hwdec-ref
          :canvas canvas))))))

(provide 'etaf-video-player-views-studio)
;;; etaf-video-player-views-studio.el ends here
