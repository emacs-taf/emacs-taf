;;; egfx-tests.el --- Public-API acceptance tests for egfx -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Tests exclusively through `egfx''s public pure-Elisp API.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'egfx)

(defun egfx-test--solid-rgba (w h r g b &optional a)
  "Build a W x H unibyte RGBA8 pixel string filled with (R G B A)."
  (let* ((n (* w h))
         (buf (make-string (* n 4) 0))
         (av (or a 255)))
    (dotimes (i n)
      (let ((o (* i 4)))
        (aset buf o r)
        (aset buf (+ o 1) g)
        (aset buf (+ o 2) b)
        (aset buf (+ o 3) av)))
    buf))

(ert-deftest egfx-test-capabilities-and-availability ()
  (should (egfx-available-p 'mock))
  (should (egfx-available-p 'ascii))
  (should (egfx-available-p 'halfblock))
  (should-not (egfx-available-p 'nonexistent-backend))
  (let ((caps (egfx-capabilities)))
    (should (plist-member caps :platform))
    (should (plist-member caps :display))
    (should (plist-member caps :gpu))
    (should (memq 'mock (plist-get caps :backends)))
    (should (memq 'ascii (plist-get caps :backends)))
    (should (numberp (plist-get caps :scale-factor)))
    (should (> (plist-get caps :scale-factor) 0.0))))

(ert-deftest egfx-test-lifecycle-and-with-canvas ()
  (let ((captured nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :background "#112233"
                          :opacity 0.9 :corner-radius 10 :z-index 2)
      (setq captured cv)
      (should (egfx-live-p cv))
      (let ((info (egfx-canvas-info cv)))
        (should (eq (plist-get info :live) t))
        (should (eq (plist-get info :backend) 'mock))
        (should (equal (plist-get info :background) "#112233"))
        (should (= (plist-get info :opacity) 0.9))
        (should (= (plist-get info :corner-radius) 10.0))
        (should (= (plist-get info :z-index) 2))))
    (should-not (egfx-live-p captured))
    ;; Idempotent close
    (should (egfx-close captured))))

(ert-deftest egfx-test-auto-pointer-and-emacs-keyboard ()
  (egfx-with-canvas (cv :in 'detached :backend 'mock)
    ;; Static canvas passes pointer through and keeps keyboard in Emacs.
    (let ((info (egfx-canvas-info cv)))
      (should (eq (plist-get info :pointer) 'pass-through))
      (should (eq (plist-get info :keyboard) 'emacs)))
    ;; Adding an item with :hover-style auto-upgrades pointer to hover.
    (egfx-add cv 'n1 :box :at '(10 10) :size '(80 40)
              :hover-style '(:fill "#223344"))
    (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'hover))
    (should (eq (plist-get (egfx-canvas-info cv) :keyboard) 'emacs))
    ;; Adding :draggable auto-upgrades pointer to capture, keyboard STILL Emacs!
    (egfx-update cv 'n1 :draggable t)
    (should (eq (plist-get (egfx-canvas-info cv) :pointer) 'capture))
    (should (eq (plist-get (egfx-canvas-info cv) :keyboard) 'emacs))
    ;; Explicit :key-mode 'raw switches keyboard for real-time games.
    (egfx-configure cv :key-mode 'raw)
    (should (eq (plist-get (egfx-canvas-info cv) :keyboard) 'raw))
    ;; Validation rejects bad values.
    (should-error (egfx-configure cv :opacity 2.0))
    (should-error (egfx-configure cv :corner-radius -1))))

(ert-deftest egfx-test-mount-targets-refresh-and-kill-buffer-cleanup ()
  (let ((resized nil)
        (rect (list :x 20 :y 30 :w 320 :h 180 :visible t)))
    (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect))
                          :backend 'mock
                          :on-resize (lambda (_c w h) (setq resized (cons w h))))
      (should (equal (egfx-canvas-size cv) '(320.0 . 180.0)))
      (should (equal resized '(320.0 . 180.0)))
      (setq rect (list :x 20 :y 30 :w 480 :h 260 :visible t))
      (egfx-refresh cv)
      (should (equal (egfx-canvas-size cv) '(480.0 . 260.0)))
      (should (equal resized '(480.0 . 260.0)))))
  ;; Inline `:in 'point' canvas closes automatically when buffer is killed.
  (let ((buf (generate-new-buffer " *egfx-inline-test*"))
        (cv nil))
    (with-current-buffer buf
      (setq cv (egfx-canvas :in 'point :columns 20 :rows 5 :backend 'mock))
      (should (egfx-live-p cv))
      (egfx-on-frame cv (lambda (_c _e _dt) nil) 30)
      (should (eq (plist-get (egfx-canvas-info cv) :animating) t)))
    (kill-buffer buf)
    (should-not (egfx-live-p cv))
    (should-not (plist-get (egfx-canvas-info cv) :animating))))

(ert-deftest egfx-test-retained-items-connectors-and-batch ()
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 640 :height 400)
    (let ((before (plist-get (egfx-canvas-info cv) :frames)))
      ;; Batch coalesces multiple adds + connector into a single submit!
      (egfx-batch cv
        (egfx-add cv 'a :box :at '(20 40) :size '(140 60) :radius 8
                  :fill "#1e293b" :text "Parser" :draggable t)
        (egfx-add cv 'b :box :at '(280 120) :size '(140 60) :radius 8
                  :fill "#1e293b" :text "Layout" :draggable t)
        (egfx-connect cv 'e1 'a 'b :stroke "#38bdf8" :curve t :arrow t))
      (should (= (- (plist-get (egfx-canvas-info cv) :frames) before) 1))
      (should (= (plist-get (egfx-canvas-info cv) :item-count) 3))
      (let ((a-spec (egfx-get cv 'a)))
        (should (eq (plist-get a-spec :type) 'box))
        (should (= (plist-get a-spec :x) 20.0))
        (should (= (plist-get a-spec :w) 140.0)))
      ;; Update with :at shorthand moves item cleanly.
      (egfx-update cv 'a :at '(60 80))
      (should (= (plist-get (egfx-get cv 'a) :x) 60.0))
      (should (= (plist-get (egfx-get cv 'a) :y) 80.0))
      ;; Removing and clearing update item count.
      (egfx-remove cv 'e1)
      (should-not (egfx-get cv 'e1))
      (should (= (plist-get (egfx-canvas-info cv) :item-count) 2))
      (egfx-clear cv)
      (should (= (plist-get (egfx-canvas-info cv) :item-count) 0)))))

(ert-deftest egfx-test-camera-hit-test-and-logical-focus ()
  (let ((focus-log nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :width 400 :height 300
                          :pan t :zoom t
                          :on-focus-change (lambda (ev)
                                             (push (plist-get ev :id) focus-log)))
      (egfx-batch cv
        (egfx-add cv 'back :box :at '(10 10) :size '(120 80) :z 1 :data 'b)
        (egfx-add cv 'front :box :at '(40 20) :size '(100 60) :z 5 :data 'f)
        (egfx-add cv 'dot :circle :at '(250 180) :radius 25 :z 2 :data 'd))
      ;; Overlap hit-test returns topmost first.
      (should (equal (egfx-hit-test cv 50 40) '(front back)))
      (should (equal (egfx-hit-test cv 250 180) '(dot)))
      (should (null (egfx-hit-test cv 390 290)))
      ;; Camera zoom & pan shift screen-to-world hit-testing.
      (egfx-camera cv :x 10 :y 10 :zoom 2.0)
      ;; World (50, 40) now appears at screen ((50-10)*2, (40-10)*2) = (80, 60).
      (should (equal (egfx-hit-test cv 80 60) '(front back)))
      ;; :center-on centers viewport on `dot' (250, 180) at zoom 1.0 -> cam (50, 30).
      (let ((cam (egfx-camera cv :zoom 1.0 :center-on 'dot)))
        (should (= (plist-get cam :x) 50.0))
        (should (= (plist-get cam :y) 30.0)))
      ;; Emacs logical focus cycles top-to-bottom, left-to-right.
      (should (null (egfx-focused cv)))
      (should (eq (egfx-focus-next cv) 'back))
      (should (eq (egfx-focused cv) 'back))
      (should (eq (egfx-focus-next cv) 'front))
      (should (eq (egfx-focus-next cv) 'dot))
      (should (eq (egfx-focus-next cv t) 'front))
      (should (equal (nreverse focus-log) '(back front dot front))))))

(ert-deftest egfx-test-animate-and-on-frame-lifecycle ()
  (let ((done-id nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock :width 300 :height 200)
      (egfx-add cv 'card :box :at '(10 20) :size '(100 50) :fill "#ff0000")
      ;; Shorthand :text / :image string args and scalar vs pair :size normalization.
      (egfx-add cv 'lbl :text "你好" :at '(10 20) :size 16 :color "#ffffff")
      (should (equal (plist-get (egfx-get cv 'lbl) :text) "你好"))
      (should (= (plist-get (egfx-get cv 'lbl) :size) 16))
      (egfx-add cv 'pic :image "/tmp/demo.png" :at '(0 0) :size '(120 80))
      (should (equal (plist-get (egfx-get cv 'pic) :file) "/tmp/demo.png"))
      (should (= (plist-get (egfx-get cv 'pic) :w) 120.0))
      ;; Zero-duration animation applies immediately and invokes :on-done.
      (egfx-animate cv 'card :at '(90 80) :fill "#00ff00" :duration 0
                    :on-done (lambda (_c id) (setq done-id id)))
      (should (eq done-id 'card))
      (should (= (plist-get (egfx-get cv 'card) :x) 90.0))
      (should (= (plist-get (egfx-get cv 'card) :y) 80.0))
      ;; Target-plist shorthand works identically to flat keyword arguments.
      (egfx-animate cv 'card '(:x 140 :y 60) :duration 0)
      (should (= (plist-get (egfx-get cv 'card) :x) 140.0))
      (should (= (plist-get (egfx-get cv 'card) :y) 60.0))
      ;; Timed animation starts loop and stops automatically when cancelled/cleared.
      (egfx-animate cv 'card :x 200 :duration 0.2 :easing 'spring)
      (should (eq (plist-get (egfx-canvas-info cv) :animating) t))
      (egfx-clear cv)
      (should-not (plist-get (egfx-canvas-info cv) :animating))
      ;; egfx-on-frame starts loop and returns to idle when cleared with nil.
      (egfx-on-frame cv (lambda (_c _e _dt) nil) 30)
      (should (eq (plist-get (egfx-canvas-info cv) :animating) t))
      (egfx-on-frame cv nil)
      (should-not (plist-get (egfx-canvas-info cv) :animating)))))

(ert-deftest egfx-test-draw-primitives-gradients-images-and-clip ()
  ;; Software fallback rasterizer checks exact pixel colors for primitives.
  (egfx-with-canvas (cv :in 'detached :backend 'ascii :width 40 :height 40)
    (egfx-draw cv
               '((:clear "#000000")
                 (:box :at (2 2) :size (16 16) :radius 4 :fill "#ff0000")
                 (:circle :at (30 10) :r 6 :fill "#00ff00")
                 (:triangle :p0 (4 36) :p1 (18 36) :p2 (11 22) :fill "#0000ff")
                 (:polygon :points ((22 22) (36 22) (36 36) (22 36))
                           :fill "#ffff00"
                           :gradient (:linear (22 22 36 22) :to "#00ffff"))
                 (:image :at (16 16) :size (8 8) :radius 2 :file "/tmp/nonexistent.png")
                 (:text :at (4 4) :text "HI" :size 8 :color "#ffffff")))
    (let ((rgba (egfx-snapshot cv :width 40 :height 40 :format 'rgba8)))
      (should (= (length rgba) (* 40 40 4)))
      ;; Inside red box at (10, 10)
      (let ((o (* (+ (* 10 40) 10) 4)))
        (should (> (aref rgba o) 200))
        (should (< (aref rgba (+ o 1)) 30)))
      ;; Inside green circle at (30, 10)
      (let ((o (* (+ (* 10 40) 30) 4)))
        (should (> (aref rgba (+ o 1)) 200))
        (should (< (aref rgba o) 30)))
      ;; Inside blue triangle at (11, 32)
      (let ((o (* (+ (* 32 40) 11) 4)))
        (should (> (aref rgba (+ o 2)) 200)))))
  ;; Unknown command signals error.
  (egfx-with-canvas (cv :in 'detached :backend 'mock)
    (should-error (egfx-draw cv '((:unknown-shape :x 1))))))

(ert-deftest egfx-test-pixels-and-snapshots ()
  (egfx-with-canvas (cv :in 'detached :backend 'halfblock :width 4 :height 4)
    (let* ((px (egfx-test--solid-rgba 4 4 250 120 40 255))
           (grid (egfx-present-pixels cv px 4 4 :format 'rgba8)))
      (should (stringp grid))
      (should (string-match-p "▀" grid))
      (let ((snap (egfx-snapshot cv :width 4 :height 4 :format 'rgba8)))
        (should (= (length snap) (* 4 4 4)))
        (should (= (aref snap 0) 250))
        (should (= (aref snap 1) 120))
        (should (= (aref snap 2) 40))))
    ;; Direct-file presentation also works on fallback backends.
    (let ((tmp (make-temp-file "egfx-px-" nil ".rgba")))
      (unwind-protect
          (progn
            (let ((coding-system-for-write 'no-conversion))
              (write-region (egfx-test--solid-rgba 4 4 30 90 210 255) nil tmp nil 'silent))
            (egfx-present-pixels cv nil 4 4 :format 'rgba8 :file tmp)
            (let ((snap (egfx-snapshot cv :width 4 :height 4 :format 'rgba8)))
              (should (= (length snap) (* 4 4 4)))
              (should (= (aref snap 0) 30))
              (should (= (aref snap 1) 90))
              (should (= (aref snap 2) 210))))
        (when (file-exists-p tmp) (delete-file tmp)))))
  ;; Kitty protocol fallback emits valid escape chunks + U+10EEEE grid.
  (let ((process-environment (cons "KITTY_WINDOW_ID=1" process-environment)))
    (egfx-with-canvas (cv :in 'detached :backend 'kitty :width 2 :height 2)
      (let* ((px (egfx-test--solid-rgba 2 2 10 200 50 255))
             (res (egfx-present-pixels cv px 2 2 :format 'rgba8)))
        (should (consp res))
        (should (string-match-p "\e_Ga=T,f=24" (car res)))
        (should (string-match-p (char-to-string #x10EEEE) (cdr res)))))))

(ert-deftest egfx-test-occlusion-detectors-and-holes ()
  (let* ((egfx-occlusion-detectors
          (list (lambda (_surf _frame)
                  '(:holes ((120 110 80 60))))))
         (rect '(:x 100 :y 100 :w 300 :h 200 :visible t)))
    (egfx-with-canvas (cv :in (list :rect-fn (lambda () rect))
                          :backend 'mock
                          :occlusion 'mask)
      (egfx-refresh cv)
      (let ((holes (plist-get (egfx-canvas-info cv) :holes)))
        (should (= (length holes) 1))
        (should (equal (car holes) '(20 10 80 60)))))))

(ert-deftest egfx-test-register-native-module ()
  (let ((caps (egfx-capabilities)))
    (if (plist-get caps :native-module-loaded)
        (let ((got nil))
          (should (egfx-register-native-module
                   (lambda (h) (setq got h) (user-ptrp h))))
          (should (user-ptrp got)))
      ;; Even without module on disk, non-function raises error.
      (should-error (egfx-register-native-module 123)))))

(ert-deftest egfx-test-multi-window-policies ()
  (egfx-with-canvas (cv :in 'detached :backend 'mock :multi-window 'active-only)
    (should (egfx-configure cv :multi-window 'mirror))
    (should (egfx-configure cv :multi-window 'hide-others))
    (should-error (egfx-configure cv :multi-window 'invalid-policy))))

(ert-deftest egfx-test-retained-scene-delta-and-metrics ()
  ;; Native/fallback text measurement returns positive logical metrics.
  (let ((m1 (egfx-measure-text "Hello World" :size 14 :font "sans"))
        (m2 (egfx-measure-text "你好世界 ETAF" :size 14 :font "sans" :weight 'bold)))
    (should (> (plist-get m1 :width) 20.0))
    (should (> (plist-get m1 :height) 10.0))
    (should (> (plist-get m2 :width) 20.0)))
  ;; Retained delta scene upsert/group/remove updates stats incrementally.
  (egfx-with-canvas (cv :in 'detached :backend 'mock :width 640 :height 480)
    (egfx-scene-apply
     cv '((:clear)
          (:bg "#0f172a")
          (:group 10 :parent 0 :z 0 :visible t :tx 0 :ty 20 :scale 1.0 :opacity 1.0)
          (:shadow 100 :group 10 :z 0 :order 1 :at (20 20) :size (200 80) :radius 12 :blur 14 :color "#00000055")
          (:box 101 :group 10 :z 0 :order 2 :at (20 20) :size (200 80) :radius 12 :fill "#1e293b")
          (:text 102 :group 10 :z 0 :order 3 :at (36 44) :text "Card 🎵" :size 14 :weight bold :color "#f8fafc")))
    (let ((st (egfx-scene-stats cv)))
      (should (= (plist-get st :items) 3))
      (should (= (plist-get st :groups) 1))
      (should (= (plist-get st :gen) 1)))
    ;; Incremental single-item update and removal.
    (egfx-scene-apply
     cv '((:box 101 :group 10 :z 0 :order 2 :at (20 20) :size (200 80) :radius 12 :fill "#334155")
          (:remove 100)))
    (let ((st (egfx-scene-stats cv)))
      (should (= (plist-get st :items) 2))
      (should (= (plist-get st :gen) 2)))
    (egfx-set-cursor cv 'hand)))

(ert-deftest egfx-test-native-call-and-container-capability ()
  (let ((caps (egfx-capabilities)))
    (should (plist-member caps :native-container)))
  (let ((called nil))
    (egfx-with-canvas (cv :in 'detached :backend 'mock
                          :native-renderer 'custom-test
                          :on-native-event (lambda (ev) (push ev called)))
      (should (eq (egfx-native-call cv 'ping "hello" 42) t))
      (should (egfx-configure cv :on-native-event nil)))
    ;; Calling on a closed canvas raises an error.
    (let ((closed nil))
      (egfx-with-canvas (cv :in 'detached :backend 'mock)
        (setq closed cv))
      (should-error (egfx-native-call closed 'ping)))))

(provide 'egfx-tests)
;;; egfx-tests.el ends here
