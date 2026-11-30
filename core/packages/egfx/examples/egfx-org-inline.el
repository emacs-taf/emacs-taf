;;; egfx-org-inline.el --- Live inline pure-Elisp GPU diagrams in Org-mode -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Standalone demonstration of `egfx' running inside vanilla GNU Emacs
;; `org-mode' with ZERO dependency on ETAF and ZERO GLSL/C code.
;;
;; Any `org-mode' source block tagged with:
;;   #+begin_src egfx :columns 58 :rows 12
;;   ((:clear "#0f172a") ...)
;;   #+end_src
;; or animated block:
;;   #+begin_src egfx-anim :columns 58 :rows 12
;;   (lambda (cv elapsed _dt) ...)
;;   #+end_src
;; renders live directly inline in the scrolling Org buffer, clipping smoothly
;; at window edges and cleaning up automatically when cleared or killed.

;;; Code:

(require 'cl-lib)
(require 'egfx)

(defvar-local egfx-org-inline--entries nil
  "Live inline `egfx-canvas' previews mounted in the current Org buffer.")

(defun egfx-org-inline--parse-header-int (header key default)
  "Extract integer value for KEY (e.g. \":columns\") from HEADER line."
  (if (and (stringp header)
           (string-match (concat (regexp-quote key) "[ \t]+\\([0-9]+\\)") header))
      (max 1 (string-to-number (match-string 1 header)))
    default))

;;;###autoload
(defun egfx-org-inline-clear ()
  "Close all live inline `egfx' previews in the current buffer."
  (interactive)
  (let ((inhibit-read-only t))
    (dolist (entry egfx-org-inline--entries)
      (let ((cv (plist-get entry :canvas))
            (ov (plist-get entry :overlay))
            (beg (plist-get entry :beg))
            (end (plist-get entry :end)))
        (when (and cv (egfx-live-p cv))
          (ignore-errors (egfx-close cv)))
        (when (overlayp ov)
          (delete-overlay ov))
        (when (and (markerp beg) (markerp end)
                   (marker-position beg) (marker-position end)
                   (< (marker-position beg) (marker-position end)))
          (delete-region beg end)
          (set-marker beg nil)
          (set-marker end nil)))))
  (setq egfx-org-inline--entries nil))

;;;###autoload
(defun egfx-org-inline-render-buffer ()
  "Render every `egfx' and `egfx-anim' block in the current Org buffer."
  (interactive)
  (egfx-org-inline-clear)
  (let ((blocks nil))
    (save-excursion
      (goto-char (point-min))
      (let ((case-fold-search t))
        (while (re-search-forward
                "^[ \t]*#\\+begin_src[ \t]+\\(egfx-anim\\|egfx-draw\\|egfx\\)\\([^\n]*\\)\n\\(\\(?:.\\|\n\\)*?\\)\n[ \t]*#\\+end_src[ \t]*$"
                nil t)
          (push (list :lang (downcase (match-string-no-properties 1))
                      :columns (egfx-org-inline--parse-header-int (match-string-no-properties 2) ":columns" 58)
                      :rows (egfx-org-inline--parse-header-int (match-string-no-properties 2) ":rows" 12)
                      :body (match-string-no-properties 3)
                      :end (copy-marker (match-end 0)))
                blocks))))
    (dolist (blk blocks)
      (let* ((lang (plist-get blk :lang))
             (cols (plist-get blk :columns))
             (rows (plist-get blk :rows))
             (body (plist-get blk :body))
             (pos (plist-get blk :end))
             (inhibit-read-only t))
        (save-excursion
          (goto-char pos)
          (let ((ins-beg (copy-marker (point)))
                (line (make-string cols ?\s)))
            (insert "\n")
            (let ((ov-beg (point)))
              (dotimes (r rows)
                (insert line)
                (when (< r (1- rows)) (insert "\n")))
              (let* ((ov-end (point))
                     (ins-end (copy-marker ov-end t))
                     (ov (make-overlay ov-beg ov-end nil t nil))
                     (cv (egfx-canvas :in ov :columns cols :rows rows
                                      :corner-radius 8 :background "#0d1117")))
                (overlay-put ov 'egfx-org-inline t)
                (if (string= lang "egfx-anim")
                    (let ((fn (eval (car (read-from-string body)) t)))
                      (when (functionp fn)
                        (egfx-on-frame cv fn 60)))
                  (let ((cmds (car (read-from-string body))))
                    (when (listp cmds)
                      (egfx-draw cv cmds))))
                (push (list :canvas cv :overlay ov :beg ins-beg :end ins-end)
                      egfx-org-inline--entries)))))
        (set-marker pos nil)))
    (egfx-refresh (current-buffer))
    (length egfx-org-inline--entries)))

;;;###autoload
(defun egfx-org-inline-demo ()
  "Open a vanilla `org-mode' buffer showcasing live pure-Elisp GPU blocks."
  (interactive)
  (let ((buf (get-buffer-create "*egfx-org-inline-demo*")))
    (with-current-buffer buf
      (egfx-org-inline-clear)
      (let ((inhibit-read-only t))
        (erase-buffer)
        (org-mode)
        (insert
         "#+TITLE: egfx 纯 Elisp Org-mode 内嵌画布演示\n\n"
         "* 实时 60 FPS 纯 Elisp 波形动画块\n\n"
         "#+begin_src egfx-anim :columns 58 :rows 12\n"
         "(lambda (cv elapsed _dt)\n"
         "  (let* ((sz (or (egfx-canvas-size cv) '(440.0 . 200.0)))\n"
         "         (w (car sz)) (h (cdr sz))\n"
         "         (cmds (list '(:clear \"#0b1120\"))))\n"
         "    (dotimes (i 24)\n"
         "      (let* ((u (/ (float i) 23.0))\n"
         "             (bx (+ 18.0 (* u (- w 44.0))))\n"
         "             (bh (+ 18.0 (* (- h 64.0) (+ 0.5 (* 0.45 (sin (+ (* u 6.0) (* elapsed 3.2))))))))\n"
         "        (push (list :box :at (list bx (- h 20.0 bh)) :size (list 11.0 bh) :radius 4.0\n"
         "                    :fill \"#38bdf8\" :gradient (list :linear (list bx (- h 20.0 bh) bx (- h 20.0)) :to \"#6366f1\"))\n"
         "              cmds)))\n"
         "    (push '(:text :at (18 14) :text \"Org-mode 内嵌 60 FPS 纯 Elisp 实时动画\" :color \"#e2e8f0\" :size 11.5) cmds)\n"
         "    (egfx-draw cv (nreverse cmds))))\n"
         "#+end_src\n\n"
         "* 静态 0% CPU 矢量图表块\n\n"
         "#+begin_src egfx :columns 58 :rows 12\n"
         "((:clear \"#0f172a\")\n"
         " (:box :at (14 12) :size (390 168) :radius 10 :fill \"#1e293b\" :stroke \"#334155\" :line-width 1.5)\n"
         " (:text :at (28 22) :text \"Org-mode 内嵌矢量图表 · Retina 中文字体\" :color \"#e2e8f0\" :size 11.5)\n"
         " (:polygon :points ((30 154) (90 124) (150 132) (210 88) (270 96) (310 60) (310 154))\n"
         "           :fill \"#38bdf866\" :gradient (:linear (30 56 30 154) :to \"#38bdf808\"))\n"
         " (:polyline :points ((30 154) (90 124) (150 132) (210 88) (270 96) (310 60))\n"
         "            :stroke \"#38bdf8\" :line-width 2.2)\n"
         " (:pie :at (358 116) :radius 28 :start -90 :sweep 215 :fill \"#22c55e\")\n"
         " (:arc :at (358 116) :radius 28 :inner-radius 16 :start 125 :sweep 145 :fill \"#f59e0b\"))\n"
         "#+end_src\n")
        (when (fboundp 'org-fold-show-all)
          (org-fold-show-all))
        (goto-char (point-min))))
    (switch-to-buffer buf)
    (with-current-buffer buf
      (egfx-org-inline-render-buffer))
    buf))

(provide 'egfx-org-inline)
;;; egfx-org-inline.el ends here
