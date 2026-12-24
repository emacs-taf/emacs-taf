;;; etaf-media-pip-kit.el --- Background audio supervisor, PiP shell & activity bridge -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Reusable media application SDK primitives built strictly on `ebox' and
;; `etaf' (zero `etaf-ui' dependency):
;; - `etaf-media-bg-audio-*': headless background audio-only `mpv --no-video'
;;   (or `ffplay -nodisp -autoexit') supervisor via `etaf-process-run'
;; - `etaf-media-pip-dimensions', `etaf-media-pip-standard-keys', and Component
;;   `etaf-media-pip-shell': standard Picture-in-Picture layout & keybindings
;; - `etaf-media-publish-activity': 2-second position-quantized wrapper around
;;   `etaf-activity-publish' / `etaf-activity-remove'

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-source)
(require 'etaf-media-probe)
(require 'etaf-media-audio)
(require 'etaf-media-controls)
(require 'etaf-media-viewer-theme)

;;;; 1. Background Audio-Only Process Supervisor

(cl-defstruct (etaf-media-bg-audio
               (:constructor etaf-media-bg-audio--make))
  "Opaque handle supervising one detached background audio-only subprocess."
  job backend target stopped)

(defun etaf-media-bg-audio--header-lines (headers)
  "Normalize HEADERS (alist, hash-table, list, or string) to `Name: Value' list."
  (let ((lines nil))
    (cond
     ((stringp headers)
      (dolist (line (split-string headers "[\r\n]+" t "[ \t]+"))
        (push line lines)))
     ((hash-table-p headers)
      (maphash (lambda (k v) (push (format "%s: %s" k v) lines)) headers))
     ((listp headers)
      (dolist (entry headers)
        (cond
         ((and (consp entry) (not (listp (cdr entry))))
          (push (format "%s: %s" (car entry) (cdr entry)) lines))
         ((stringp entry)
          (push (string-trim entry) lines))))))
    (nreverse lines)))

(defun etaf-media-bg-audio--mpv-cmd (mpv-bin target spec)
  "Build `mpv --no-video' command list for TARGET from SPEC."
  (let ((start (plist-get spec :start-seconds))
        (vol (plist-get spec :volume))
        (spd (plist-get spec :speed))
        (proxy (plist-get spec :proxy))
        (hdrs (etaf-media-bg-audio--header-lines (plist-get spec :headers))))
    (append
     (list mpv-bin "--no-video" "--no-terminal"
           "--audio-display=no" "--keep-open=no")
     (when (and (numberp start) (> start 0))
       (list (format "--start=%.3f" (float start))))
     (when (numberp vol)
       (list (format "--volume=%d" (max 0 (min 150 (round vol))))))
     (when (and (numberp spd) (> spd 0) (/= spd 1))
       (list (format "--speed=%g" spd)))
     (when (and (stringp proxy) (not (string-empty-p proxy)))
       (list (format "--http-proxy=%s" proxy)))
     (mapcar (lambda (h) (format "--http-header-fields-append=%s" h)) hdrs)
     (list "--" target))))

(defun etaf-media-bg-audio--ffplay-cmd (ffplay-bin target spec)
  "Build `ffplay -nodisp -autoexit' command list for TARGET from SPEC."
  (let ((start (plist-get spec :start-seconds))
        (vol (plist-get spec :volume))
        (spd (plist-get spec :speed))
        (proxy (plist-get spec :proxy))
        (hdrs (plist-get spec :headers)))
    (append
     (list ffplay-bin "-nodisp" "-autoexit" "-hide_banner" "-loglevel" "error")
     (when (numberp vol)
       (list "-volume" (number-to-string (max 0 (min 100 (round vol))))))
     (when (and (numberp start) (> start 0))
       (list "-ss" (format "%.3f" (float start))))
     (when (and (numberp spd) (> spd 0) (/= spd 1))
       (list "-af" (format "atempo=%g" spd)))
     (when (etaf-video--url-p target)
       (etaf-video--http-arguments hdrs proxy))
     (list target))))

(defun etaf-media-bg-audio-start (&rest spec)
  "Launch a detached headless audio-only `mpv' (or `ffplay') process from SPEC.
SPEC is a keyword plist supporting `:url', `:file', `:audio-url', `:headers',
`:proxy', `:start-seconds', `:volume', `:speed', and `:on-exit'.  Returns an
opaque handle for `etaf-media-bg-audio-stop' and `etaf-media-bg-audio-live-p'."
  (let* ((audio-url (plist-get spec :audio-url))
         (file (plist-get spec :file))
         (url (plist-get spec :url))
         (target (cond
                  ((and (stringp audio-url) (not (string-empty-p audio-url)))
                   audio-url)
                  ((and (stringp file) (not (string-empty-p file)))
                   (expand-file-name file))
                  ((and (stringp url) (not (string-empty-p url)))
                   url)
                  (t (user-error "Background audio requires :audio-url, :file, or :url"))))
         (on-exit (plist-get spec :on-exit))
         (mpv-bin (executable-find "mpv"))
         (ffplay-bin (unless mpv-bin
                       (executable-find (or etaf-video-ffplay-program "ffplay"))))
         (backend (cond (mpv-bin 'mpv)
                        (ffplay-bin 'ffplay)
                        (t (user-error "Neither mpv nor ffplay executable found"))))
         (cmd (if (eq backend 'mpv)
                  (etaf-media-bg-audio--mpv-cmd mpv-bin target spec)
                (etaf-media-bg-audio--ffplay-cmd ffplay-bin target spec)))
         (handle (etaf-media-bg-audio--make :backend backend :target target)))
    (setf (etaf-media-bg-audio-job handle)
          (etaf-process-run
           cmd
           :detached t
           :name "etaf-media-bg-audio"
           :callback
           (lambda (res)
             (unless (etaf-media-bg-audio-stopped handle)
               (setf (etaf-media-bg-audio-stopped handle) t)
               (when (functionp on-exit)
                 (let ((arity (func-arity on-exit)))
                   (if (eql (cdr arity) 0)
                       (funcall on-exit)
                     (funcall on-exit res))))))))
    handle))

(defun etaf-media-bg-audio-live-p (handle)
  "Return non-nil while background audio HANDLE is actively running."
  (and (etaf-media-bg-audio-p handle)
       (not (etaf-media-bg-audio-stopped handle))
       (etaf-media-bg-audio-job handle)
       (etaf-process-live-p (etaf-media-bg-audio-job handle))
       t))

(defun etaf-media-bg-audio-stop (handle)
  "Stop background audio HANDLE idempotently; return non-nil if it was running."
  (when (etaf-media-bg-audio-p handle)
    (let ((job (etaf-media-bg-audio-job handle))
          (was-open (not (etaf-media-bg-audio-stopped handle))))
      (setf (etaf-media-bg-audio-stopped handle) t)
      (and was-open job (etaf-process-cancel job)))))

;;;; 2. Standard PiP Kit (Dimensions, Keys & Pure Host Shell)

(defun etaf-media-pip-dimensions (&optional preset)
  "Return standard `(WIDTH . HEIGHT)' cell dimensions for PiP PRESET.
PRESET is `compact', `default' (or nil), or `large'."
  (pcase (or preset 'default)
    ((or 'compact 'small) '(42 . 15))
    ((or 'default 'medium) '(60 . 20))
    ('large '(78 . 25))
    (_ (user-error "Unknown PiP preset %S (expected compact, default, or large)"
                   preset))))

(defun etaf-media-pip-standard-keys (&rest actions)
  "Build standard ETAF `:keys' bindings plist/alist for PiP from ACTIONS.
Supports `:on-toggle' (`SPC'), `:on-close' (`q'), `:on-restore' (`RET'),
`:on-seek-back' (`<left>'), `:on-seek-forward' (`<right>'), `:on-mute' (`m'),
`:on-prev' (`['), and `:on-next' (`]')."
  (let ((on-toggle (plist-get actions :on-toggle))
        (on-close (plist-get actions :on-close))
        (on-restore (plist-get actions :on-restore))
        (on-back (plist-get actions :on-seek-back))
        (on-fwd (plist-get actions :on-seek-forward))
        (on-mute (plist-get actions :on-mute))
        (on-prev (plist-get actions :on-prev))
        (on-next (plist-get actions :on-next)))
    (delq
     nil
     (list
      (when (functionp on-toggle) (list "SPC" on-toggle "播放 / 暂停"))
      (when (functionp on-close) (list "q" on-close "关闭画中画"))
      (when (functionp on-restore) (list "RET" on-restore "回到主界面"))
      (when (functionp on-back) (list "<left>" on-back "快退"))
      (when (functionp on-fwd) (list "<right>" on-fwd "快进"))
      (when (functionp on-mute) (list "m" on-mute "静音 / 取消静音"))
      (when (functionp on-prev) (list "[" on-prev "上一项"))
      (when (functionp on-next) (list "]" on-next "下一项"))))))

(defun etaf-media-pip--shell-btn (label help on-press fg hover-bg &optional width)
  "Build one compact single-row pure-Host PiP control button."
  (etaf-node
   'box
   (list :width (list 'ch (or width 3)) :height '(lh 1) :flex-shrink 0
         :text-align 'center :overflow 'hidden :wrap-mode 'none
         :color fg :hover-style (list :background-color hover-bg)
         :role 'button :tab-index 0 :pointer 'hand
         :aria-label help :help-echo help :on-press on-press)
   (list (etaf-node 'text nil (list label)))))

(defun etaf-media-pip--shell-header (title-str ink muted accent hover on-restore on-close)
  "Build 1-row PiP card header with TITLE-STR and optional restore/close buttons."
  (etaf-node
   'flex '(:width stretch :height (lh 1) :align-items center
           :justify-content space-between :padding ((lh 0) (ch 1))
           :column-gap (ch 1))
   (delq
    nil
    (list
     (etaf-node 'box '(:flex-grow 1 :flex-basis (ch 0) :min-width (ch 0)
                       :height (lh 1) :overflow hidden :wrap-mode none)
                (list (etaf-node 'text (list :font-weight 'bold :color ink)
                                 (list title-str))))
     (when (functionp on-restore)
       (etaf-media-pip--shell-btn "↩" "回到主界面 (RET)" on-restore accent hover 3))
     (when (functionp on-close)
       (etaf-media-pip--shell-btn "✕" "关闭画中画 (q)" on-close muted hover 3))))))

(defun etaf-media-pip--shell-transport (is-playing pct clock-str accent hover track muted on-toggle)
  "Build 1-row PiP transport bar with play/pause button, progress bar and clock."
  (etaf-node
   'flex '(:width stretch :height (lh 1) :align-items center
           :padding ((lh 0) (ch 1)) :column-gap (ch 1))
   (delq
    nil
    (list
     (when (functionp on-toggle)
       (etaf-media-pip--shell-btn
        (if is-playing "⏸" "▶")
        (if is-playing "暂停 (SPC)" "播放 (SPC)")
        on-toggle accent hover 3))
     (etaf-node
      'flex '(:flex-grow 1 :flex-basis (ch 0) :min-width (ch 4) :height (lh 1))
      (list (etaf-node 'etaf-media--scrubber
                       (list :min 0 :max 100 :bar-height 20
                             :value pct :color accent :track-color track
                             :disabled t :label "画中画进度")
                       nil)))
     (etaf-node 'box (list :flex-shrink 0 :height '(lh 1) :color muted)
                (list (etaf-node 'text nil (list clock-str))))))))

(etaf-define-component etaf-media-pip-shell
    (&key title subtitle status playing position duration video-view
          on-toggle on-close on-restore palette compact)
  "Standard pure-Host (`ebox'/`etaf') Picture-in-Picture card shell."
  :render
  (let* ((is-compact (and (etaf-media--reactive-value compact) t))
         (is-playing (and (etaf-media--reactive-value playing) t))
         (title-str (or (etaf-media--reactive-value title) "画中画"))
         (sub-str (etaf-media--reactive-value subtitle))
         (stat-str (etaf-media--reactive-value status))
         (pos-val (etaf-media--reactive-value position))
         (dur-val (etaf-media--reactive-value duration))
         (bg (or (plist-get palette :panel) (plist-get palette :bg) "#15171F"))
         (stage-bg (or (plist-get palette :stage) "#050607"))
         (ink (or (plist-get palette :ink) "#F1F3F8"))
         (muted (or (plist-get palette :muted) "#9AA3B2"))
         (accent (or (plist-get palette :accent) "#4C8DFF"))
         (hover (or (plist-get palette :hover) "#2D3345"))
         (track (or (plist-get palette :chip) "#232836"))
         (border (or (plist-get palette :border-inactive) "#2D364A"))
         (pct (if (and (numberp pos-val) (numberp dur-val) (> dur-val 0))
                  (max 0.0 (min 100.0 (* 100.0 (/ (float pos-val) dur-val))))
                0.0))
         (clock-str (cond
                     ((and (numberp pos-val) (numberp dur-val) (> dur-val 0))
                      (format "%s / %s"
                              (etaf-media--clock pos-val)
                              (etaf-media--clock dur-val)))
                     ((numberp pos-val) (etaf-media--clock pos-val))
                     (t (or stat-str (if is-playing "播放中" "已暂停")))))
         (keys (etaf-media-pip-standard-keys
                :on-toggle on-toggle :on-close on-close :on-restore on-restore))
         (slot-children (cond
                         ((and video-view (listp video-view)
                               (not (keywordp (car-safe video-view)))
                               (not (symbolp (car-safe video-view))))
                          video-view)
                         (video-view (list video-view))
                         (t (etaf-current-slot 'default)))))
    (etaf-node
     'column
     (append (list :width 'stretch :background-color bg :color ink
                   :border (list '(px 1) 'solid border) :item-gap '(lh 0))
             (when keys (list :keys keys)))
     (delq
      nil
      (list
       (etaf-media-pip--shell-header
        title-str ink muted accent hover on-restore on-close)
       (when (and (not is-compact) (or sub-str stat-str))
         (etaf-node
          'flex '(:width stretch :height (lh 1) :align-items center
                  :justify-content space-between :padding ((lh 0) (ch 1)))
          (delq
           nil
           (list
            (etaf-node 'box '(:flex-grow 1 :min-width (ch 0) :height (lh 1)
                              :overflow hidden :wrap-mode none)
                       (list (etaf-node 'text (list :color muted)
                                        (list (or sub-str "")))))
            (when stat-str
              (etaf-node 'text (list :color accent) (list stat-str)))))))
       (when slot-children
         (etaf-node 'flex (list :width 'stretch :justify-content 'center
                                :align-items 'center :background-color stage-bg)
                    slot-children))
       (etaf-media-pip--shell-transport
        is-playing pct clock-str accent hover track muted on-toggle))))))

;;;; 3. 2-Second Position-Quantized Live Activity Bridge

(defvar etaf-media--activity-quant-cache (make-hash-table :test #'equal)
  "Last published `(PLAYING TITLE SUBTITLE BUCKET-2S)' tuple keyed by activity ID.")

(defun etaf-media-publish-activity (id &rest state)
  "Publish or clear 2-second position-quantized live media activity ID.
With `:clear t' in STATE, clears activity ID via `etaf-activity-remove'.
Otherwise skips redundant `etaf-activity-publish' calls when `:playing',
`:title', `:subtitle', and `(floor (/ (or position 0) 2.0))' are unchanged."
  (unless id
    (user-error "Activity ID must be non-nil"))
  (if (plist-get state :clear)
      (progn
        (remhash id etaf-media--activity-quant-cache)
        (etaf-activity-remove id))
    (let* ((playing (if (plist-member state :playing)
                        (and (plist-get state :playing) t)
                      (not (eq (plist-get state :state) 'paused))))
           (title (plist-get state :title))
           (subtitle (plist-get state :subtitle))
           (position (plist-get state :position))
           (duration (plist-get state :duration))
           (bucket (floor (/ (float (max 0 (or position 0))) 2.0)))
           (quant-key (list playing title subtitle bucket))
           (existing (and (equal quant-key
                                 (gethash id etaf-media--activity-quant-cache))
                          (etaf-activity-get id))))
      (or existing
          (progn
            (puthash id quant-key etaf-media--activity-quant-cache)
            (etaf-activity-publish
             id
             (list :kind (or (plist-get state :kind) 'media)
                   :app (or (plist-get state :app) id)
                   :state (or (plist-get state :state)
                              (if playing 'active 'paused))
                   :priority (or (plist-get state :priority) 60)
                   :title (or title "媒体播放")
                   :subtitle subtitle
                   :compact (or (plist-get state :compact)
                                (format "%s %s"
                                        (if playing "▶" "⏸")
                                        (or title "媒体")))
                   :icon (plist-get state :icon)
                   :tone (plist-get state :tone)
                   :progress (or (plist-get state :progress)
                                 (when (and (numberp duration) (> duration 0))
                                   (list :value (min (round duration) (* bucket 2))
                                         :max (round duration)
                                         :unit 'seconds)))
                   :actions (plist-get state :actions)
                   :open (plist-get state :open)
                   :owner-runtime (plist-get state :owner-runtime))))))))

(provide 'etaf-media-pip-kit)
;;; etaf-media-pip-kit.el ends here
