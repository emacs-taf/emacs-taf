;;; egfx-multi-window-demo.el --- Multi-window policy & scroll-clipping demo -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Splits the frame into two windows showing the same buffer containing a live
;; pure-Elisp 60 FPS `egfx-canvas'.  Switch between `mirror', `active-only',
;; and `hide-others' policies with keys `1', `2', `3', and scroll either window
;; to verify smooth top/bottom viewport clipping.

;;; Code:

(require 'egfx)

(defun egfx-multi-window-demo--render (cv elapsed _dt)
  "Render animated gradient wave bars into CV at ELAPSED seconds."
  (let* ((sz (or (egfx-canvas-size cv) '(420.0 . 260.0)))
         (w (car sz))
         (h (cdr sz))
         (cols 18)
         (gap 6.0)
         (bw (max 8.0 (/ (- w 32.0 (* (1- cols) gap)) cols)))
         (cmds (list '(:clear "#0b1120"))))
    (dotimes (i cols)
      (let* ((u (/ (float i) (max 1 (1- cols))))
             (phase (+ (* u 4.5) (* elapsed 2.4)))
             (amp (+ 0.25 (* 0.72 (+ 0.5 (* 0.5 (sin phase))))))
             (bh (* (- h 66.0) amp))
             (x (+ 16.0 (* i (+ bw gap))))
             (y (- h 20.0 bh)))
        (push (list :box :at (list x y) :size (list bw bh) :radius 4.0
                    :fill "#14b8a6"
                    :gradient (list :linear (list x y x (- h 20.0)) :to "#f97316"))
              cmds)))
    (push '(:text :at (16 14) :text "多窗口策略演示 · 按 1/2/3 切换同步模式"
                  :color "#f8fafc" :size 12.0)
          cmds)
    (egfx-draw cv (nreverse cmds))))

;;;###autoload
(defun egfx-multi-window-demo-open ()
  "Open a side-by-side split-window demo for `egfx' multi-window policies."
  (interactive)
  (let ((buf (get-buffer-create "*egfx-multi-window-demo*")))
    (with-current-buffer buf
      (erase-buffer)
      (insert "egfx 多窗口策略与滚动裁剪演示 (纯 Elisp 60 FPS)\n")
      (insert "按键: [1] mirror  [2] active-only  [3] hide-others  [C-x o] 切换窗口  [q] 退出\n")
      (dotimes (i 6)
        (insert (format "顶部文本行 %02d — 上下滚动可验证 GPU 边缘裁剪。\n" (1+ i))))
      (insert "\n")
      (let* ((cv (egfx-canvas
                  :in 'point :columns 54 :rows 16
                  :corner-radius 8
                  :multi-window 'mirror))
             (set-policy
              (lambda (mode)
                (when (egfx-live-p cv)
                  (egfx-configure cv :multi-window mode)
                  (egfx-refresh)
                  (message "egfx :multi-window -> %s" mode)))))
        (egfx-on-frame cv #'egfx-multi-window-demo--render 60)
        (insert "\n")
        (dotimes (i 24)
          (insert (format "底部文本行 %02d — 按 C-x o 在左右窗口之间切换焦点。\n" (1+ i))))
        (local-set-key (kbd "1") (lambda () (interactive) (funcall set-policy 'mirror)))
        (local-set-key (kbd "2") (lambda () (interactive) (funcall set-policy 'active-only)))
        (local-set-key (kbd "3") (lambda () (interactive) (funcall set-policy 'hide-others)))
        (local-set-key (kbd "q") #'kill-current-buffer)
        (goto-char (point-min))))
    (delete-other-windows)
    (switch-to-buffer buf)
    (let ((other (split-window-right)))
      (set-window-buffer other buf))
    (egfx-refresh)))

(provide 'egfx-multi-window-demo)
;;; egfx-multi-window-demo.el ends here
