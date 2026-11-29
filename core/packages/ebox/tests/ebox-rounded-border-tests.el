;;; -*- lexical-binding: t; -*-
;;; ebox-rounded-border-tests.el --- Rounded frame public behaviour

(require 'ebox-test-support)

(ert-deftest ebox-rounded-frame-preserves-content-geometry-and-activation ()
  "Rounding is paint only; native labels and keyboard targets stay live."
  (let ((presses 0))
    (ebox-test-with-mounted
        (buffer root
                (list 'column :background-color "#eef2f7"
                      (list 'box :id "control" :width '(ch 24)
                            :padding '((lh 1) (ch 2)) :tab-index 0
                            :background-color "#ffffff"
                            :border '((px 1) solid "#8798ae")
                            :keymap (ebox-keymap-create
                                     :activate (lambda () (cl-incf presses)))
                            '(text :id "label" "Apply 60.183"))))
      (let* ((control (car (ebox-selector-query root "#control")))
             (label (car (ebox-selector-query root "#label")))
             (geometry (ebox-node-geometry control)))
        (ebox-focus control buffer)
        (dolist (radius '(8 16 100 0 7))
          (ebox-node-put control :border-radius (list 'px radius))
          (let ((current (ebox-node-geometry control))
                (focused (eq control (ebox-focused-node buffer))))
            (should (equal current geometry))
            (should focused))
          (should (string-match-p "Apply 60\\.183" (ebox-test-buffer-text buffer)))
          (ebox-activate)
          (ebox-activate (ebox-node-position label)))
        (should (= presses 10))
        (ebox-node-set-text label "Applied 59.125")
        (should (string-match-p "Applied 59\\.125" (ebox-test-buffer-text buffer)))
        (let ((snapshot (ebox-test-buffer-text buffer)))
          (ebox-unmount-buffer buffer)
          (should-not (ebox-buffer-root buffer))
          (ebox-node-set-text label "Detached")
          (should (equal snapshot (ebox-test-buffer-text buffer))))))))

(ert-deftest ebox-rounded-frame-never-removes-corner-glyphs ()
  "A corner cutting through native ink falls back without clipping text."
  (dolist (label '("W" "界" "60.183"))
    (ebox-test-with-mounted
        (buffer root
                (list 'box :width '(ch 24) :height '(lh 1)
                      :background-color "#ffffff"
                      :border '((px 1) solid "#8798ae") label))
      (let ((original (ebox-test-buffer-text buffer)))
        (dolist (radius '(2 7 16 100))
          (ebox-node-put root :border-radius (list 'px radius))
          (should (equal original (ebox-test-buffer-text buffer))))))))

(ert-deftest ebox-rounded-frame-keeps-nonuniform-borders-and-header-content ()
  "A header band and nonuniform border fallback keep the same geometry."
  (ebox-test-with-mounted
      (buffer root
              '(column :width (ch 30) :background-color "#ffffff"
                       :border-top ((px 1) solid "#8798ae")
                       :border-right ((px 1) solid "#8798ae")
                       :border-bottom ((px 1) solid "#8798ae")
                       :border-left ((px 1) solid "#8798ae")
                       (box :background-color "#eaf0f7"
                            :padding ((lh 1) (ch 2)) "Clip inspector")
                       (box :padding ((lh 1) (ch 2)) "60.183 seconds")))
    (let ((geometry (ebox-node-geometry root)))
      (ebox-node-put root :border-radius '(px 16))
      (dolist (border '(((px 1) solid "#8798ae")
                        ((px 3) solid "#8798ae")
                        ((px 1) solid "#cc3344")))
        (ebox-node-put root :border-left border)
        (let ((current (ebox-node-geometry root)))
          (should (equal current geometry)))
        (should (string-match-p "Clip inspector" (ebox-test-buffer-text buffer)))
        (should (string-match-p "60\\.183 seconds" (ebox-test-buffer-text buffer)))))))

(ert-deftest ebox-rounded-frame-paints-only-its-outer-horizontal-edges ()
  "A square text frame paints only its outer horizontal edges."
  (ebox-test-with-mounted
      (buffer _root
              '(box :width (ch 24) :padding ((lh 1) (ch 2))
                    :background-color "#f8fafc"
                    :border ((px 1) solid "#b7c4d5")
                    :border-radius (px 7) "60.183"))
    (let* ((lines (split-string (ebox-test-buffer-text buffer) "\n"))
           (first (substring (nth 0 lines) 0 1))
           (middle (substring (nth 1 lines) 0 1))
           (last (substring (nth 2 lines) 0 1)))
      (should (equal first "┌"))
      (should (equal middle "│"))
      (should (equal last "└"))
      (should (string-match-p "60\\.183" (nth 1 lines))))))

(ert-deftest ebox-block-padding-accepts-pixels-and-preserves-block-axis ()
  "Block padding accepts `(px N)' alongside `lh'/`vh'/`%', while `:height'/`:top' keep block units."
  ;; Four-side `:padding (px 4)' and two-value `:padding ((px 8) (ch 2))' compile cleanly.
  (let ((c1 (ebox-style-compile-declarations '(:padding (px 4))))
        (c2 (ebox-style-compile-declarations '(:padding ((px 8) (ch 2))))))
    (should (equal (plist-get c1 'ebox/padding-block-start) '(px 4)))
    (should (equal (plist-get c1 'ebox/padding-block-end) '(px 4)))
    (should (equal (plist-get c1 'ebox/padding-inline-start) '(px 4)))
    (should (equal (plist-get c2 'ebox/padding-block-start) '(px 8)))
    (should (equal (plist-get c2 'ebox/padding-inline-start) '(ch 2))))
  ;; Non-padding block properties still reject `px'.
  (should-error (ebox-style-compile-declarations '(:height (px 16)))
                :type 'ebox-size-error)
  (should-error (ebox-style-compile-declarations '(:top (px 4)))
                :type 'ebox-size-error)
  (should-error (ebox-style-compile-declarations '(:margin-top (px 4)))
                :type 'ebox-size-error)
  ;; Mounted bordered boxes with `(px N)' block padding keep expected line heights.
  (ebox-test-with-mounted
      (buffer root
              '(column :width (ch 30)
                       (box :id "pad4" :width (ch 24)
                            :padding (px 4)
                            :border ((px 1) solid "#8798ae")
                            "Hello")
                       (box :id "pad8" :width (ch 24)
                            :padding ((px 8) (ch 2))
                            :background-color "#f8fafc"
                            :border ((px 1) solid "#8798ae")
                            "Audio")))
    (let* ((p4 (car (ebox-selector-query root "#pad4")))
           (p8 (car (ebox-selector-query root "#pad8")))
           (g4 (ebox-node-geometry p4))
           (g8 (ebox-node-geometry p8)))
      (should (= 3 (plist-get g4 :height)))
      (should (= 3 (plist-get g8 :height)))
      (should (string-match-p "Hello" (ebox-test-buffer-text buffer)))
      (should (string-match-p "Audio" (ebox-test-buffer-text buffer))))))

(ert-deftest ebox-wide-graphic-cursor-hides-and-restores-cleanly ()
  "Mounted buffers hide `cursor-type' over wide image slices and restore it on text."
  (ebox-test-with-mounted
      (buffer _root '(column :width (ch 30) (text "Normal line") (text "Second line")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (wide-disp '((slice 0 0 240 16) (image :type svg :data "<svg/>")))
            (narrow-disp '((slice 0 0 2 16) (image :type svg :data "<svg/>"))))
        ;; Start with an explicit box cursor on normal text.
        (setq-local cursor-type 'box)
        (goto-char (point-min))
        (run-hooks 'post-command-hook)
        (should (eq cursor-type 'box))
        ;; Tag char 1 with a wide image slice and char 2 with a narrow icon slice.
        (put-text-property (point-min) (1+ (point-min)) 'display wide-disp)
        (put-text-property (1+ (point-min)) (+ 2 (point-min)) 'display narrow-disp)
        ;; Point on wide image hides cursor-type without losing the saved setting.
        (goto-char (point-min))
        (run-hooks 'post-command-hook)
        (should (null cursor-type))
        ;; Point on narrow inline icon restores the user's original box cursor.
        (goto-char (1+ (point-min)))
        (run-hooks 'post-command-hook)
        (should (eq cursor-type 'box))
        ;; Moving back onto wide image hides again, then plain text restores again.
        (goto-char (point-min))
        (run-hooks 'post-command-hook)
        (should (null cursor-type))
        (goto-char (+ 3 (point-min)))
        (run-hooks 'post-command-hook)
        (should (eq cursor-type 'box))
        ;; An application that explicitly sets cursor-type nil stays nil everywhere.
        (setq-local cursor-type nil)
        (goto-char (point-min))
        (run-hooks 'post-command-hook)
        (should (null cursor-type))
        (goto-char (+ 3 (point-min)))
        (run-hooks 'post-command-hook)
        (should (null cursor-type))))))

;;; ebox-rounded-border-tests.el ends here
