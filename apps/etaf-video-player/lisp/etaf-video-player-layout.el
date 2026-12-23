;;; etaf-video-player-layout.el --- Layout fitting, HUD publishing & mpv sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Viewport geometry, canvas fitting, fringe styling, libmpv telemetry & filter
;; synchronization, and zero-reflow Retained-Host HUD publishing for
;; `etaf-video-player'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-video-player-theme)
(require 'etaf-video-player-media)
(require 'etaf-video-player-history)
(require 'etaf-video-player-views)
(require 'etaf-video-player-model)

(defun etaf-video-player--window (player)
  "Return a live window displaying PLAYER's buffer, or nil."
  (let ((buffer (etaf-video-player--player-buffer player)))
    (and buffer (buffer-live-p buffer) (get-buffer-window buffer t))))

(defun etaf-video-player--frame (player)
  "Return the frame showing PLAYER's buffer, or the selected frame."
  (if-let* ((window (etaf-video-player--window player)))
      (window-frame window)
    (selected-frame)))

(defun etaf-video-player--cell (&optional runtime)
  "Return the cell RUNTIME draws as (CHAR-WIDTH . LINE-HEIGHT) pixels."
  (let* ((buffer (and runtime (etaf-runtime-mounted-p runtime)
                      (etaf-runtime-buffer runtime)))
         (window (and buffer (buffer-live-p buffer)
                      (get-buffer-window buffer t)))
         (frame (if window (window-frame window) (selected-frame)))
         (metrics (condition-case _err
                      (if (and runtime (etaf-runtime-mounted-p runtime))
                          (etaf-display-metrics runtime)
                        (etaf-display-metrics))
                    (etaf-runtime-error nil))))
    (cons (max 1 (or (plist-get metrics :char-width) (frame-char-width frame)))
          (max 1 (or (plist-get metrics :line-height)
                     (frame-char-height frame))))))

(defun etaf-video-player--rows-for-columns (aspect columns &optional runtime)
  "Return the row count of an ASPECT frame COLUMNS cells wide."
  (let* ((cell (etaf-video-player--cell runtime))
         (scale (* aspect (/ (float (cdr cell)) (car cell)))))
    (max 1 (round (/ columns scale)))))

(defun etaf-video-player--columns-for-rows (aspect rows &optional runtime)
  "Return the column count of an ASPECT frame ROWS cells tall."
  (let* ((cell (etaf-video-player--cell runtime))
         (scale (* aspect (/ (float (cdr cell)) (car cell)))))
    (max 1 (round (* rows scale)))))

(defun etaf-video-player--stage-budget
    (viewport-width viewport-rows cell left-open right-open &optional fullscreen)
  "Compute responsive pane geometry for viewport, CELL, drawers and FULLSCREEN."
  (let* ((cw (max 1 (car cell)))
         (viewport-cols (max 1 (/ viewport-width cw)))
         (trans-rows (if fullscreen
                         (+ 2 (if (>= viewport-rows 14) 1 0)
                            (if (>= viewport-rows 8) 1 0))
                       etaf-video-player--bar-rows))
         (chrome-rows (if fullscreen (+ 1 trans-rows) etaf-video-player--chrome-rows))
         (body-rows (max 2 (- viewport-rows chrome-rows)))
         (can-sidebar (and (not fullscreen)
                           (>= viewport-cols etaf-video-player--sidebar-min-cols)))
         (can-aside (and (not fullscreen)
                         (>= viewport-cols etaf-video-player--aside-min-cols)
                         (>= body-rows etaf-video-player--aside-min-body-rows)))
         (sidebar (and can-sidebar left-open))
         (details (and can-aside right-open))
         (tier (cond ((>= viewport-cols etaf-video-player--aside-min-cols) 'wide)
                     ((>= viewport-cols etaf-video-player--sidebar-min-cols) 'medium)
                     (t 'compact)))
         (gutter (if fullscreen 0 etaf-video-player--gutter-cols))
         (stage-left-ch (if sidebar (+ etaf-video-player--sidebar-cols gutter) gutter))
         (stage-right-ch (if details (+ etaf-video-player--aside-cols gutter) gutter))
         (stage-width-px (max cw (- viewport-width (* (+ stage-left-ch stage-right-ch) cw)))))
    (list :sidebar sidebar :details details :can-sidebar can-sidebar :can-aside can-aside
          :tier tier :body-rows body-rows :trans-rows trans-rows
          :cols viewport-cols
          :stage-left-ch stage-left-ch :stage-right-ch stage-right-ch
          :stage-left-px (* stage-left-ch cw)
          :stage-width-px stage-width-px)))

(defun etaf-video-player--fit-grid
    (spec mode width-px height-rows cell &optional caption-row aspect-override)
  "Return (COLUMNS . ROWS) fitting SPEC in MODE inside WIDTH-PX by HEIGHT-ROWS."
  (let* ((aspect (etaf-video-player--aspect spec aspect-override))
         (cell-width (car cell))
         (cell-height (cdr cell))
         (usable-rows (if (and caption-row (> height-rows 2))
                          (1- height-rows)
                        (max 1 height-rows)))
         (available-width (float (max 1 width-px)))
         (available-height (float (max 1 (* usable-rows cell-height))))
         (fit-height (min available-height (/ available-width aspect)))
         (fit-width (* fit-height aspect))
         (columns (min (max 1 (floor fit-width cell-width))
                       (max 1 (floor available-width cell-width))))
         (rows (min (max 1 (floor fit-height cell-height)) usable-rows)))
    (if (and (eq mode 'color)
             (integerp etaf-video-player-color-columns)
             (> etaf-video-player-color-columns 0)
             (> columns etaf-video-player-color-columns))
        (let* ((limited (max 1 etaf-video-player-color-columns))
               (scale (* aspect (/ (float cell-height) cell-width))))
          (cons limited (min rows (max 1 (round (/ limited scale))))))
      (cons columns rows))))

(defun etaf-video-player--center-in-stage
    (grid stage-left stage-top stage-width stage-rows cell-width &optional caption-row)
  "Return centered (LEFT-PX . TOP-ROWS) for GRID inside the stage box."
  (let* ((usable-rows (if (and caption-row (> stage-rows 2))
                          (1- stage-rows)
                        stage-rows))
         (left (+ stage-left
                  (max 0 (floor (- stage-width (* (car grid) cell-width)) 2))))
         (top (+ stage-top
                 (max 0 (/ (- usable-rows (cdr grid)) 2)))))
    (cons left top)))

(defun etaf-video-player--fit-fringe (player &optional window)
  "Keep the player window's own fringe painted without touching the frame."
  (let* ((buffer (etaf-video-player--player-buffer player))
         (window (or window (etaf-video-player--window player))))
    (when (and buffer (buffer-live-p buffer))
      (with-current-buffer buffer
        (face-remap-set-base 'fringe
                             :background (etaf-video-player-color :panel2)))
      (when (and window (window-live-p window)
                 (plist-get (etaf-display-capabilities (window-frame window)) :graphic))
        (let* ((left (car (window-fringes window)))
               (cell (car (etaf-video-player--cell (etaf-runtime-for-buffer buffer))))
               (width (- (window-pixel-width window) left))
               (rest (if (> cell 0) (mod width cell) 0)))
          (set-window-fringes window left rest nil t))))))

(defun etaf-video-player--sync-layout (player)
  "Publish PLAYER's framework viewport and fit its canvas to the stage budget."
  (when-let* ((buffer (etaf-video-player--player-buffer player))
              (runtime (and (buffer-live-p buffer)
                            (etaf-runtime-for-buffer buffer)))
              ((etaf-runtime-mounted-p runtime)))
    (etaf-video-player--fit-fringe player)
    (let* ((raw-viewport (etaf-runtime-viewport runtime))
           (cur-layout (etaf-value (etaf-video-player--player-layout-ref player)))
           (committed-rows (cdr-safe cur-layout))
           (win (get-buffer-window buffer t))
           (viewport (if (and (consp raw-viewport)
                              (integerp committed-rows)
                              win (window-live-p win)
                              (etaf-transient-space-borrowed-p win committed-rows))
                         (cons (car raw-viewport) committed-rows)
                       raw-viewport))
           (vp-width (or (car-safe viewport) 0))
           (vp-rows (or (cdr-safe viewport) 0)))
      (when (and (> vp-width 0) (> vp-rows 0))
        (if (etaf-video-player--player-welcome player)
            (unless (equal viewport
                           (etaf-value (etaf-video-player--player-layout-ref player)))
              (etaf-set-value (etaf-video-player--player-layout-ref player) viewport))
          (etaf-video-player--sync-active-layout
           player runtime viewport vp-width vp-rows))))
    t))

(defun etaf-video-player--sync-active-layout (player runtime viewport vp-width vp-rows)
  "Commit non-welcome layout refs for PLAYER on RUNTIME."
  (let* ((cell (etaf-video-player--cell runtime))
         (fullscreen (and (etaf-value (etaf-video-player--player-fullscreen-ref player)) t))
         (budget (etaf-video-player--stage-budget
                  vp-width vp-rows cell
                  (etaf-video-player--left-open player)
                  (etaf-video-player--right-open player)
                  fullscreen))
         (stage-width (plist-get budget :stage-width-px))
         (stage-rows (plist-get budget :body-rows))
         (caption-row (etaf-video-player--caption-row-p player))
         (aspect-ov (etaf-value (etaf-video-player--player-aspect-ref player)))
         (explicit (etaf-video-player--player-explicit-grid player))
         (grid (if explicit
                   (cons (etaf-video-player--columns player)
                         (etaf-video-player--rows player))
                 (etaf-video-player--fit-grid
                  (etaf-video-player--spec player)
                  (etaf-video-player--mode player)
                  stage-width stage-rows cell caption-row aspect-ov)))
         (origin (etaf-video-player--center-in-stage
                  grid (plist-get budget :stage-left-px)
                  etaf-video-player--stage-top-fallback
                  stage-width stage-rows (car cell) caption-row)))
    (etaf-batch
      (unless (equal viewport (etaf-value (etaf-video-player--player-layout-ref player)))
        (etaf-set-value (etaf-video-player--player-layout-ref player) viewport))
      (unless (equal origin (etaf-value (etaf-video-player--player-stage-ref player)))
        (etaf-set-value (etaf-video-player--player-stage-ref player) origin))
      (unless explicit
        (unless (eql (car grid) (etaf-value (etaf-video-player--player-columns-ref player)))
          (etaf-set-value (etaf-video-player--player-columns-ref player) (car grid)))
        (unless (eql (cdr grid) (etaf-value (etaf-video-player--player-rows-ref player)))
          (etaf-set-value (etaf-video-player--player-rows-ref player) (cdr grid)))))))

(defun etaf-video-player--fit (player)
  "Fit PLAYER's canvas and panes synchronously when mounted."
  (let* ((buf (etaf-video-player--player-buffer player))
         (rt (and buf (buffer-live-p buf) (etaf-runtime-for-buffer buf))))
    (cond
     ((and rt (etaf-runtime-mounted-p rt))
      (etaf-video-player--sync-layout player))
     (rt
      (etaf-next-tick (lambda () (etaf-video-player--sync-layout player))))
     (t
      (etaf-video-player--fit-fringe player)))))

(defun etaf-video-player--safe-get-prop (handle name type)
  "Read libmpv property NAME of TYPE on HANDLE, or nil if unmounted."
  (condition-case _err
      (etaf-video-get-property handle name type)
    (user-error nil)))

(defun etaf-video-player--sync-mpv-telemetry (player state)
  "Synchronize live tracks, chapters, hwdec and subtitle state from libmpv."
  (let* ((handle (etaf-video-player--active-handle player))
         (engine (or (plist-get state :engine) 'ffmpeg))
         (backend (plist-get state :render-backend)))
    (unless (eq engine (etaf-value (etaf-video-player--player-engine-ref player)))
      (etaf-set-value (etaf-video-player--player-engine-ref player) engine))
    (when (and backend
               (not (eq backend (etaf-value (etaf-video-player--player-backend-ref player)))))
      (etaf-set-value (etaf-video-player--player-backend-ref player) backend))
    (when (eq engine 'mpv)
      (let* ((now (float-time))
             (last-meta (etaf-video-player--player-mpv-meta-at player))
             (have-tracks (etaf-value (etaf-video-player--player-tracks-ref player))))
        (when (or (null last-meta) (null have-tracks) (>= (- now last-meta) 2.0))
          (setf (etaf-video-player--player-mpv-meta-at player) now)
          (etaf-video-player--apply-mpv-metadata player handle state have-tracks))))))

(defun etaf-video-player--apply-mpv-metadata (player handle state have-tracks)
  "Query libmpv properties on HANDLE and publish changed refs to PLAYER."
  (let* ((raw-tracks (etaf-video-player--safe-get-prop handle "track-list" 'node))
         (primary-sid (etaf-video-player--safe-get-prop handle "sid" 'int))
         (secondary-sid (etaf-video-player--safe-get-prop handle "secondary-sid" 'int))
         (tracks (and (listp raw-tracks)
                      (etaf-video-player--parse-mpv-tracks raw-tracks primary-sid)))
         (raw-ch (etaf-video-player--safe-get-prop handle "chapter-list" 'node))
         (dur (or (plist-get state :duration)
                  (plist-get (etaf-video-player--spec player) :duration)))
         (chapters (and (listp raw-ch) (> (length raw-ch) 0)
                        (etaf-video-player--parse-mpv-chapters raw-ch dur)))
         (hwdec (etaf-video-player--safe-get-prop handle "hwdec-current" 'string))
         (sub-vis (etaf-video-player--safe-get-prop handle "sub-visibility" 'bool))
         (has-sub-sel (cl-some (lambda (tr)
                                 (and (eq (plist-get tr :type) 'sub)
                                      (plist-get tr :selected)))
                               tracks))
         (sub-active (and sub-vis has-sub-sel t))
         (norm-sec (and (integerp secondary-sid) (> secondary-sid 0) secondary-sid)))
    (unless (equal tracks have-tracks)
      (etaf-set-value (etaf-video-player--player-tracks-ref player) tracks))
    (unless (equal norm-sec (etaf-value (etaf-video-player--player-secondary-sid-ref player)))
      (etaf-set-value (etaf-video-player--player-secondary-sid-ref player) norm-sec))
    (when (and chapters
               (not (equal chapters (etaf-value (etaf-video-player--player-chapters-ref player)))))
      (etaf-set-value (etaf-video-player--player-chapters-ref player) chapters))
    (unless (equal hwdec (etaf-value (etaf-video-player--player-hwdec-ref player)))
      (etaf-set-value (etaf-video-player--player-hwdec-ref player) hwdec))
    (unless (eq sub-active (etaf-video-player--subtitle-on player))
      (etaf-set-value (etaf-video-player--player-subtitle-on-ref player) sub-active))))

(defun etaf-video-player--sync-mpv-vf (player)
  "Compose and apply libmpv's `vf' chain for rotation, mirror and color EQ."
  (when (etaf-video-player--mpv-p player)
    (let* ((deg (or (etaf-value (etaf-video-player--player-rotate-ref player)) 0))
           (mirror (etaf-value (etaf-video-player--player-mirror-ref player)))
           (b (or (etaf-value (etaf-video-player--player-brightness-ref player)) 0))
           (c (or (etaf-value (etaf-video-player--player-contrast-ref player)) 0))
           (s (or (etaf-value (etaf-video-player--player-saturation-ref player)) 0))
           (filters
            (delq nil
                  (list
                   (pcase deg (90 "transpose=1") (180 "hflip,vflip") (270 "transpose=2") (_ nil))
                   (when mirror "hflip")
                   (when (or (/= b 0) (/= c 0) (/= s 0))
                     (format "eq=brightness=%.3f:contrast=%.3f:saturation=%.3f"
                             (/ (float b) 200.0)
                             (max 0.0 (+ 1.0 (/ (float c) 100.0)))
                             (max 0.0 (+ 1.0 (/ (float s) 100.0)))))))))
      (etaf-video-set-property (etaf-video-player--active-handle player)
                               "vf" (mapconcat #'identity filters ",")))))

(defun etaf-video-player--update-host (player ref text)
  "Update PLAYER's mounted retained Host REF to TEXT when present."
  (when-let* ((runtime (etaf-runtime-for-buffer (etaf-video-player--player-buffer player)))
              ((etaf-runtime-mounted-p runtime))
              ((etaf-host-ref-position runtime ref)))
    (etaf-runtime-update-host-content runtime ref text)))

(defun etaf-video-player--publish-pip-status
    (player kind clock-text duration-text caption-row subtitle-text)
  "Push Retained-Host updates to PLAYER's active PiP buffer when live."
  (when-let* ((pbuf (etaf-pip-buffer etaf-video-player--pip-id))
              ((buffer-live-p pbuf))
              (prt (etaf-runtime-for-buffer pbuf))
              ((etaf-runtime-mounted-p prt)))
    (let* ((bounds (etaf-pip-bounds etaf-video-player--pip-id))
           (pcols (or (plist-get bounds :cols) 58))
           (p-time (cond ((eq kind 'buffering) (if (< pcols 44) "···" "··· 缓冲中"))
                         ((>= pcols 52) (format "%s / %s" clock-text duration-text))
                         ((>= pcols 30) clock-text)
                         (t "")))
           (p-sub (if (and caption-row (stringp subtitle-text)
                           (not (string-empty-p subtitle-text)))
                      (concat "CC  " subtitle-text)
                    ""))
           (p-updates nil))
      (unless (equal p-time (etaf-video-player--player-pip-clock-text player))
        (setf (etaf-video-player--player-pip-clock-text player) p-time)
        (when (etaf-runtime-host-props-for prt etaf-video-player--pip-time-ref)
          (push (cons etaf-video-player--pip-time-ref p-time) p-updates)))
      (unless (equal p-sub (etaf-video-player--player-pip-subtitle-text player))
        (setf (etaf-video-player--player-pip-subtitle-text player) p-sub)
        (when (etaf-runtime-host-props-for prt etaf-video-player--pip-subtitle-ref)
          (push (cons etaf-video-player--pip-subtitle-ref p-sub) p-updates)))
      (when p-updates
        (etaf-runtime-update-host-contents prt p-updates)))))

(defun etaf-video-player--collect-main-updates
    (player state duration position total caption-row subtitle-text)
  "Compute and cache changed main-buffer Retained-Host leaf entries for PLAYER."
  (let* ((scrubbing-seek (etaf-video-player--scrubbing-p player 'seek))
         (scrubbing-vol (etaf-video-player--scrubbing-p player 'volume))
         (hud (etaf-video-player--hud state))
         (clock-text (etaf-video-player--clock position))
         (duration-text (etaf-video-player--duration-label player position total))
         (volume-text (format "%d%%" (round (etaf-video-player--volume player))))
         (context-text (etaf-video-player--context-line player position))
         (updates nil))
    (unless (equal hud (etaf-video-player--player-hud-text player))
      (setf (etaf-video-player--player-hud-text player) hud)
      (push (cons etaf-video-player--hud-ref hud) updates))
    (unless (or scrubbing-seek (equal clock-text (etaf-video-player--player-clock-text player)))
      (setf (etaf-video-player--player-clock-text player) clock-text)
      (push (cons etaf-video-player--time-ref clock-text) updates))
    (unless (equal duration-text (etaf-video-player--player-duration-text player))
      (setf (etaf-video-player--player-duration-text player) duration-text)
      (push (cons etaf-video-player--duration-ref duration-text) updates))
    (unless (or scrubbing-vol (equal volume-text (etaf-video-player--player-volume-text player)))
      (setf (etaf-video-player--player-volume-text player) volume-text)
      (push (cons etaf-video-player--volume-ref volume-text) updates))
    (when (and caption-row
               (not (equal subtitle-text (etaf-video-player--player-subtitle-text player))))
      (setf (etaf-video-player--player-subtitle-text player) subtitle-text)
      (push (cons etaf-video-player--subtitle-ref
                  (if (string-empty-p subtitle-text) " " subtitle-text))
            updates))
    (unless (equal context-text (etaf-video-player--player-context-text player))
      (setf (etaf-video-player--player-context-text player) context-text)
      (push (cons etaf-video-player--context-ref
                  (if (string-empty-p context-text) " " context-text))
            updates))
    (list :updates updates :clock clock-text :duration duration-text
          :scrub-seek scrubbing-seek :total (or total duration))))

(defun etaf-video-player--publish-status (player runtime state duration)
  "Publish changed status Hosts of PLAYER through the retained boundary."
  (let* ((err (plist-get state :error))
         (position (or (plist-get state :position) 0))
         (total (or (plist-get state :duration) duration))
         (kind (etaf-video-player--status-kind state))
         (caption-row (etaf-video-player--caption-row-p player))
         (subtitle-text (when caption-row
                          (etaf-video-player--subtitle-display-text player position)))
         (ch (etaf-video-player-media-chapter-at
              (etaf-video-player--active-chapters player) position))
         (ch-idx (and ch (plist-get ch :index)))
         (diff (etaf-video-player--collect-main-updates
                player state duration position total caption-row subtitle-text))
         (updates (plist-get diff :updates))
         (clock-text (plist-get diff :clock))
         (duration-text (plist-get diff :duration)))
    (unless (eq kind (etaf-value (etaf-video-player--player-status-kind-ref player)))
      (etaf-set-value (etaf-video-player--player-status-kind-ref player) kind))
    (unless (eql ch-idx (etaf-value (etaf-video-player--player-active-chapter-ref player)))
      (etaf-set-value (etaf-video-player--player-active-chapter-ref player) ch-idx))
    (when (and err (not (equal err (etaf-video-player--player-last-error player))))
      (setf (etaf-video-player--player-last-error player) err)
      (message "etaf-video-player: %s" err))
    (when (and updates runtime (etaf-runtime-mounted-p runtime))
      (let* ((vp (etaf-runtime-viewport runtime))
             (cw (max 1 (car (etaf-video-player--cell runtime))))
             (cols (max 24 (/ (or (car-safe vp) 960) cw)))
             (c-time (cond ((eq kind 'buffering) (if (< cols 44) "···" "··· 缓冲中"))
                           ((>= cols 52) (format "%s / %s" clock-text duration-text))
                           ((>= cols 30) clock-text)
                           (t "")))
             (all-updates (if (etaf-host-ref-position runtime etaf-video-player--cinema-time-ref)
                              (cons (cons etaf-video-player--cinema-time-ref c-time) updates)
                            updates))
             (present (cl-remove-if-not
                       (lambda (entry) (etaf-host-ref-position runtime (car entry)))
                       (nreverse all-updates))))
        (when present
          (etaf-runtime-update-host-contents runtime present))))
    (etaf-video-player--publish-pip-status
     player kind clock-text duration-text caption-row subtitle-text)
    (unless (plist-get diff :scrub-seek)
      (let ((pct (if (and (numberp total) (> total 0))
                     (/ (round (* 10.0 (max 0.0 (min 100.0 (* 100.0 (/ (float position) total))))))
                        10.0)
                   0.0)))
        (unless (eql pct (etaf-value (etaf-video-player--player-progress-ref player)))
          (etaf-set-value (etaf-video-player--player-progress-ref player) pct))))))

(provide 'etaf-video-player-layout)
;;; etaf-video-player-layout.el ends here
