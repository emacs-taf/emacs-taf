;;; etaf-media-workbench-tests.el --- Tests for etaf-media watch workbench -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-media)

(ert-deftest etaf-media-workbench-controller-actions-and-state ()
  "Watch controller drives play/pause, seek, speed, volume, and mute cleanly."
  (let* ((calls nil)
         (saved nil)
         (fake-state (list :playing t :position 12.0 :duration 120.0
                           :buffering nil :ended nil :error nil))
         (watch (etaf-media-watch-create
                 :handle 'test-watch-handle
                 :interval nil
                 :on-save-progress (lambda (_w pos dur)
                                     (push (cons pos dur) saved)))))
    (unwind-protect
        (cl-letf (((symbol-function 'etaf-video-state)
                   (lambda (h)
                     (if (eq h 'test-watch-handle) fake-state
                       (user-error "Not mounted"))))
                  ((symbol-function 'etaf-video-toggle-playback)
                   (lambda (_h)
                     (push 'toggle calls)
                     (plist-put fake-state :playing
                                (not (plist-get fake-state :playing)))))
                  ((symbol-function 'etaf-video-seek)
                   (lambda (_h sec)
                     (push (list 'seek sec) calls)
                     (plist-put fake-state :position sec)))
                  ((symbol-function 'etaf-video-set-speed)
                   (lambda (_h spd) (push (list 'speed spd) calls)))
                  ((symbol-function 'etaf-video-set-volume)
                   (lambda (_h vol) (push (list 'volume vol) calls)))
                  ((symbol-function 'etaf-video-set-audio)
                   (lambda (_h aud) (push (list 'audio aud) calls))))
          (should (etaf-media-watch-p watch))
          (etaf-media-watch-tick watch)
          (let ((snap (etaf-media-watch-state watch)))
            (should (eq (plist-get snap :playing) t))
            (should (= (plist-get snap :position) 12.0))
            (should (= (plist-get snap :duration) 120.0))
            (should (= (plist-get snap :progress) 10.0)))
          ;; Pause saves progress
          (should-not (etaf-media-watch-play-pause watch))
          (should (= (length saved) 2)) ; 1st from playing tick, 2nd from pause
          ;; Relative & clamped seek
          (should (= (etaf-media-watch-seek watch 10 t) 22.0))
          (should (= (etaf-media-watch-seek watch 999) 120.0))
          (should (= (etaf-media-watch-seek watch -50) 0.0))
          ;; Speed numeric, cycle, up, down, reset
          (should (= (etaf-media-watch-set-speed watch 1.5) 1.5))
          (should (= (etaf-media-watch-set-speed watch 'up) 2))
          (should (= (etaf-media-watch-set-speed watch 'cycle) 0.5))
          (should (= (etaf-media-watch-set-speed watch 'reset) 1))
          ;; Mute & auto-unmute on volume raise
          (should (etaf-media-watch-toggle-mute watch))
          (should (etaf-value (etaf-media-watch-ref watch :muted)))
          (should-not (etaf-value (etaf-media-watch-ref watch :audio)))
          (should (= (etaf-media-watch-set-volume watch 75) 75))
          (should-not (etaf-value (etaf-media-watch-ref watch :muted)))
          (should (etaf-value (etaf-media-watch-ref watch :audio)))
          (should (= (etaf-media-watch-set-volume watch 50 t) 100))
          (should (member '(volume 75) calls))
          (should (member '(audio t) calls)))
      (etaf-media-watch-dispose watch))))

(ert-deftest etaf-media-workbench-4hz-retained-hud-and-eof ()
  "4Hz tick updates Retained-Host HUD leaves without reflow and fires EOF once."
  (let* ((buf (generate-new-buffer " *watch-hud-test*"))
         (fake-state (list :playing t :position 30.0 :duration 60.0
                           :buffering nil :ended nil :error nil))
         (ended-count 0)
         (tick-count 0)
         (closed nil)
         (watch nil)
         (rt nil)
         (timers-before (copy-sequence timer-list)))
    (unwind-protect
        (cl-letf (((symbol-function 'etaf-video-state)
                   (lambda (_h) fake-state)))
          (setq watch (etaf-media-watch-create
                       :handle 'hud-test-handle
                       :buffer buf
                       :interval 0.25
                       :subtitle-fn (lambda (pos)
                                      (if (>= pos 45.0) "Second cue" "First cue"))
                       :on-ended (lambda (_w) (setq ended-count (1+ ended-count)))
                       :on-tick (lambda (_w _st) (setq tick-count (1+ tick-count)))
                       :on-close (lambda (_w) (setq closed t))))
          (etaf-mount
           buf
           (lambda ()
             (etaf-node
              'column (list :width '(ch 80) :height '(lh 10))
              (list
               (etaf-node 'etaf-media-watch-topbar
                          (list :title "Demo Clip" :badge "1 / 3"
                                :cols 80 :fs-mode 'window
                                :on-exit (lambda () nil))
                          nil)
               (etaf-node 'etaf-media-watch-stage
                          (list :watch watch :aspect '(16 . 9)
                                :stage-cols 64 :stage-rows 4 :cw 8 :lh 16
                                :show-subtitle t)
                          nil)
               (etaf-node 'etaf-media-watch-hud
                          (list :watch watch :px-w 640 :cols 80 :rows 10
                                :cw 8 :ref-prefix "test-hud")
                          nil)))))
          (setq rt (etaf-runtime-for-buffer buf))
          (etaf-media-watch-tick watch)
          (should (= tick-count 1))
          (let ((text (with-current-buffer buf (buffer-string))))
            (should (string-match-p "0:30 / 1:00" text))
            (should (string-match-p "First cue" text)))
          ;; Advance to 48s & EOF: ended fires strictly once across repeated ticks
          (plist-put fake-state :position 48.0)
          (plist-put fake-state :ended t)
          (etaf-media-watch-tick watch)
          (etaf-media-watch-tick watch)
          (should (= ended-count 1))
          (let ((text (with-current-buffer buf (buffer-string))))
            (should (string-match-p "0:48 / 1:00" text))
            (should (string-match-p "Second cue" text)))
          ;; Timer is live before dispose, cancelled on dispose, zero leaks
          (let ((new-timers (cl-set-difference timer-list timers-before :test #'eq)))
            (should (= (length new-timers) 1))
            (etaf-media-watch-dispose watch)
            (should closed)
            (should (plist-get (etaf-media-watch-state watch) :disposed))
            (should-not (memq (car new-timers) timer-list))))
      (when (and watch (not (plist-get (etaf-media-watch-state watch) :disposed)))
        (etaf-media-watch-dispose watch))
      (when (and rt (etaf-runtime-mounted-p rt))
        (etaf-unmount rt))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest etaf-media-workbench-fullscreen-pip-keys-and-scope-dispose ()
  "Watch controller handles fullscreen, PiP, keymap overrides, and scope dispose."
  (let* ((buf (generate-new-buffer " *watch-fs-test*"))
         (fs-events nil)
         (pip-closed nil)
         (scope (etaf-effect-scope :detached t))
         (watch nil)
         (timers-before (copy-sequence timer-list))
         (tm nil))
    (unwind-protect
        (progn
          (etaf-scope-run
           scope
           (lambda ()
             (setq watch
                   (etaf-media-watch-create
                    :buffer buf
                    :pip-id 'test-watch-pip
                    :interval 0.25
                    :on-fullscreen-change (lambda (m) (push m fs-events))
                    :on-pip-close (lambda (_w) (setq pip-closed t))))))
          (setq tm (car (cl-set-difference timer-list timers-before :test #'eq)))
          (should (timerp tm))
          ;; Fullscreen toggle window -> exit
          (should (eq (etaf-media-watch-toggle-fullscreen watch 'window) 'window))
          (should (eq (etaf-value (etaf-media-watch-ref watch :fullscreen)) 'window))
          (should-not (etaf-media-watch-toggle-fullscreen watch 'window))
          (should (equal (nreverse fs-events) '(window nil)))
          ;; Canvas fit preserves aspect ratio within bounds
          (let ((fit (etaf-media-watch-fit-canvas '(1920 . 1080) 80 20 8 16)))
            (should (<= (car fit) 80))
            (should (<= (cdr fit) 20))
            (should (> (car fit) 4)))
          ;; Keymap defaults + override replacement
          (let* ((custom-called nil)
                 (keys (etaf-media-watch-keys
                        watch
                        :on-prev (lambda () nil)
                        :extra (list (list "q" (lambda () (setq custom-called t)) "Exit")))))
            (should (assoc "SPC" keys))
            (should (assoc "f" keys))
            (should (assoc "v" keys))
            (should (assoc "P" keys))
            (funcall (cadr (assoc "q" keys)))
            (should custom-called))
          ;; Scope disposal cleanly stops timer & marks watch disposed
          (etaf-scope-stop scope)
          (should (plist-get (etaf-media-watch-state watch) :disposed))
          (should-not (memq tm timer-list))
          (should-not pip-closed))
      (when (and watch (not (plist-get (etaf-media-watch-state watch) :disposed)))
        (etaf-media-watch-dispose watch))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(provide 'etaf-media-workbench-tests)
;;; etaf-media-workbench-tests.el ends here
