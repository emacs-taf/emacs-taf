;;; ebox-inline-optimal.el --- Knuth-Plass paragraph breaking for Ebox -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Implements `:wrap-mode optimal' paragraph breaking and justification for
;; Ebox inline paragraphs by delegating semantic break planning to Ring-0
;; `ekp-layout-plan' while preserving Ebox face, node-ownership, and
;; interaction text properties.

;;; Code:

(require 'cl-lib)
(require 'ekp)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-inline)

(defun ebox--ekp-eligible-pieces-p (pieces)
  "Return non-nil when PIECES can be planned by `ekp-layout-plan'."
  (and pieces
       (null (ebox--ctx-measure-override))
       (cl-every (lambda (piece)
                   (and (not (integerp (cdr piece)))
                        (not (and ebox--editing
                                  (assq (cdr piece) ebox--editing)))
                        (ebox--display-free-p (car piece))))
                 pieces)))

(defun ebox--ekp-hyphen-part (clean pos)
  "Return a discretionary hyphen inheriting properties at POS in CLEAN."
  (let ((h (copy-sequence "-"))
        (props (and (> (length clean) 0)
                    (text-properties-at (min (max 0 pos) (1- (length clean)))
                                        clean))))
    (while props
      (unless (eq (car props) 'display)
        (put-text-property 0 1 (car props) (cadr props) h))
      (setq props (cddr props)))
    h))

(defun ebox--ekp-render-plan-line (clean pline padface)
  "Build `(LINE-STRING . PIXEL-WIDTH)' from CLEAN, PLINE, and PADFACE."
  (let* ((lstart (ekp-layout-line-source-start pline))
         (lend (ekp-layout-line-source-end pline))
         (lead (ekp-layout-line-leading-pixel pline))
         (gaps (ekp-layout-line-gaps pline))
         (ngaps (length gaps))
         (cursor lstart)
         (parts nil)
         (g 0))
    (when (> lead 0)
      (push (ebox--space lead padface) parts))
    (while (< g ngaps)
      (let* ((gap (aref gaps g))
             (gs (ekp-layout-gap-source-start gap))
             (ge (ekp-layout-gap-source-end gap))
             (target (ekp-layout-gap-target-pixel gap)))
        (when (< cursor gs)
          (push (substring clean cursor gs) parts))
        (when (> target 0)
          (let ((prop-pos (if (< gs ge) gs (max lstart (1- gs)))))
            (push (ebox--unit-space target clean prop-pos) parts)))
        (setq cursor ge
              g (1+ g))))
    (when (< cursor lend)
      (push (substring clean cursor lend) parts))
    (when (ekp-layout-line-hyphen-p pline)
      (push (ebox--ekp-hyphen-part clean (1- lend)) parts))
    (let ((line-str (ebox--join (nreverse parts))))
      (cons line-str (ebox--line-width line-str)))))

(defun ebox--ekp-plan-segment (seg width align padface)
  "Plan hard-line segment SEG at WIDTH with `ekp-layout-plan', or return nil."
  (if (zerop (length seg))
      (list (cons "" 0))
    (let* ((buf (or (ebox--ctx-measure-buffer) (current-buffer)))
           (plan (with-current-buffer buf
                   (let ((ekp-alignment (if (eq align 'justify)
                                            'justify
                                          'ragged-right)))
                     (ekp-layout-plan seg width)))))
      (unless (eq (ekp-layout-plan-state plan) 'natural)
        (let* ((clean (ekp-layout-plan-string plan))
               (plines (ekp-layout-plan-lines plan))
               (n (length plines)))
          (if (zerop n)
              (list (cons "" 0))
            (let ((i 0) out)
              (while (< i n)
                (push (ebox--ekp-render-plan-line clean (aref plines i) padface)
                      out)
                (setq i (1+ i)))
              (nreverse out))))))))

(defun ebox--ekp-break-lines (pieces width align padface _clip)
  "Break PIECES to WIDTH pixels using EKP Knuth-Plass paragraph planning.
Return `((LINE-STRING . PIXEL-WIDTH) ...)', or nil when PIECES require Ebox's
unit-level greedy breaker."
  (when (and (> width 0) (ebox--ekp-eligible-pieces-p pieces))
    (let ((full (apply #'concat (mapcar #'car pieces)))
          (pos 0)
          (ok t)
          lines)
      (while (and ok pos)
        (let* ((nl (string-search "\n" full pos))
               (seg (substring full pos (or nl (length full))))
               (planned (ebox--ekp-plan-segment seg width align padface)))
          (if (null planned)
              (setq ok nil)
            (dolist (entry planned) (push entry lines))
            (setq pos (and nl (1+ nl))))))
      (and ok (nreverse lines)))))

(defcustom ebox-optimal-line-break-function #'ebox--ekp-break-lines
  "Function breaking `:wrap-mode optimal' paragraphs into `(LINE . PIXELS)'.
Called with `(PIECES WIDTH ALIGN PADFACE CLIP)'.  Returning nil falls back to
Ebox's built-in kinsoku word breaker."
  :type 'function
  :group 'ebox)

(provide 'ebox-inline-optimal)

;;; ebox-inline-optimal.el ends here
