;;; ekp-dp.el --- Knuth-Plass dynamic programming and C bridge -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Knuth-Plass badness/demerits calculation, 1D optimal DP, 2D
;; looseness/parshape DP, and native C module dispatch for EKP.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ekp-params)
(require 'ekp-utils)
(require 'ekp-para)

;; Defined by the dynamic module (native/ekp.dylib | .so | .dll)
(declare-function ekp-c-set-penalties "ext:ekp")
(declare-function ekp-c-break-with-arrays "ext:ekp")
(declare-function ekp-c-break-batch "ext:ekp")

(defconst ekp--infinite-badness 10000
  "Badness value treated as infinitely bad (matches TeX).")

;;;; Badness, Fitness, and Demerits

(defun ekp--compute-badness (adjustment-pixel flexibility-pixel)
  "Compute Knuth-Plass badness from ADJUSTMENT-PIXEL and FLEXIBILITY-PIXEL.
Returns 0 if no adjustment needed, 10000 (infinite) if impossible."
  (declare (pure t) (side-effect-free t))
  (cond
   ((= adjustment-pixel 0) 0)
   ((<= flexibility-pixel 0) ekp--infinite-badness)
   (t (let ((ratio (/ (float adjustment-pixel) flexibility-pixel)))
        (min ekp--infinite-badness (* 100 (expt (abs ratio) 3)))))))

(defun ekp--compute-fitness-class (adjustment-pixel flexibility-pixel)
  "Classify line tightness from ADJUSTMENT-PIXEL and FLEXIBILITY-PIXEL.
Return the fitness class 0-3: 0=tight (shrunk), 1=decent, 2=loose,
3=very-loose."
  (declare (pure t) (side-effect-free t))
  (if (<= flexibility-pixel 0)
      1
    (let ((ratio (/ (float adjustment-pixel) flexibility-pixel)))
      (cond
       ((< ratio -0.5) 0)
       ((< ratio 0.5) 1)
       ((< ratio 1.0) 2)
       (t 3)))))

(defun ekp--compute-demerits (badness penalty prev-fitness curr-fitness
                                      end-with-hyphenp prev-hyphen-count)
  "Compute K-P demerits for a line break.
BADNESS is the line badness, PENALTY is break penalty (e.g., hyphen).
PREV-FITNESS and CURR-FITNESS are fitness classes of adjacent lines.
END-WITH-HYPHENP is non-nil when the line ends at a hyphen point, and
PREV-HYPHEN-COUNT counts the consecutive hyphenated lines before it."
  (let* ((base (expt (+ ekp-line-penalty badness) 2))
         (with-penalty (+ base (* penalty penalty)))
         (fitness-delta (abs (- prev-fitness curr-fitness)))
         (with-fitness (if (> fitness-delta 1)
                           (+ with-penalty ekp-adjacent-fitness-penalty)
                         with-penalty))
         (hyphen-count (if end-with-hyphenp (1+ prev-hyphen-count) 0)))
    (if end-with-hyphenp
        (+ with-fitness (* ekp-consecutive-hyphen-penalty
                           hyphen-count hyphen-count))
      with-fitness)))

;;;; Shared DP Pass Context and Line Scorer

(cl-defstruct (ekp--dp-ctx (:constructor ekp--dp-ctx-create))
  "Immutable arrays and stretch budgets for one DP pass."
  para n hyph-flags ideal-p min-p max-p g-ideal g-shrink g-stretch
  lead trail breaks-ok tail-pro hyph-px hyph-pro max-pro
  lws-st mws-st cws-st lws-sh mws-sh cws-sh extra-st emerg-p emerg-st)

(defun ekp--dp-max-protrude (tail-pro hyph-pro)
  "Return the maximum protrusion width across TAIL-PRO and HYPH-PRO."
  (let ((best (max 0 (or hyph-pro 0))))
    (dotimes (i (length tail-pro))
      (let ((v (aref tail-pro i)))
        (when (> v best)
          (setq best v))))
    best))

(defun ekp--hyphen-flags (hyphen-positions n)
  "Return a `bool-vector' of length N flagging HYPHEN-POSITIONS."
  (let ((v (make-bool-vector (max n 1) nil)))
    (dotimes (j (length hyphen-positions))
      (aset v (aref hyphen-positions j) t))
    v))

(defun ekp--dp-make-ctx (para allow-emergency)
  "Build an `ekp--dp-ctx' for PARA with ALLOW-EMERGENCY."
  (let* ((n (length (ekp-para-boxes para)))
         (params (ekp-para-glue-params para))
         (tail-pro (ekp-para-tail-protrudes para))
         (hyph-pro (ekp-para-hyphen-protrude para)))
    (ekp--dp-ctx-create
     :para para
     :n n
     :hyph-flags (ekp--hyphen-flags (ekp-para-hyphen-positions para) n)
     :ideal-p (ekp-para-ideal-prefixs para)
     :min-p (ekp-para-min-prefixs para)
     :max-p (ekp-para-max-prefixs para)
     :g-ideal (ekp-para-glue-ideals para)
     :g-shrink (ekp-para-glue-shrinks para)
     :g-stretch (ekp-para-glue-stretches para)
     :lead (ekp-para-lead-spaces para)
     :trail (ekp-para-trail-spaces para)
     :breaks-ok (ekp-para-breaks-allowed para)
     :tail-pro tail-pro
     :hyph-px (ekp-para-hyphen-pixel para)
     :hyph-pro hyph-pro
     :max-pro (ekp--dp-max-protrude tail-pro hyph-pro)
     :lws-st (plist-get params :lws-stretch)
     :mws-st (plist-get params :mws-stretch)
     :cws-st (plist-get params :cws-stretch)
     :lws-sh (plist-get params :lws-shrink)
     :mws-sh (plist-get params :mws-shrink)
     :cws-sh (plist-get params :cws-shrink)
     :extra-st (or (plist-get params :extra-stretch) 0)
     :emerg-p allow-emergency
     :emerg-st (if allow-emergency
                   (ekp--resolved-emergency-stretch-pixel)
                 0))))

(defun ekp--dp-span-metrics (ctx i k target-width)
  "Return [LW IDEAL MINW EFF-MAXW HYPHEN-P UNHYPH-MINW] for line I..K.
CTX holds the paragraph arrays; TARGET-WIDTH is unprotruded line width."
  (let* ((end-with-hyphenp (aref (ekp--dp-ctx-hyph-flags ctx) (1- k)))
         (hyph-w (if end-with-hyphenp (ekp--dp-ctx-hyph-px ctx) 0))
         (lw (+ target-width
                (if end-with-hyphenp
                    (ekp--dp-ctx-hyph-pro ctx)
                  (aref (ekp--dp-ctx-tail-pro ctx) k))))
         (lg-ideal (aref (ekp--dp-ctx-g-ideal ctx) i))
         (lg-min (- lg-ideal (aref (ekp--dp-ctx-g-shrink ctx) i)))
         (lg-max (+ lg-ideal (aref (ekp--dp-ctx-g-stretch ctx) i)))
         (ideal-p (ekp--dp-ctx-ideal-p ctx))
         (raw-ideal (- (aref ideal-p k) (aref ideal-p i) lg-ideal))
         (space-w (ekp--line-stripped-space-pixel
                   raw-ideal i k
                   (ekp--dp-ctx-lead ctx) (ekp--dp-ctx-trail ctx)))
         (ideal (+ (- raw-ideal space-w) hyph-w))
         (min-p (ekp--dp-ctx-min-p ctx))
         (max-p (ekp--dp-ctx-max-p ctx))
         (unhyph-minw (- (aref min-p k) (aref min-p i) lg-min space-w))
         (minw (+ unhyph-minw hyph-w))
         (maxw (+ (- (aref max-p k) (aref max-p i) lg-max space-w)
                  hyph-w (ekp--dp-ctx-extra-st ctx))))
    (vector lw ideal minw (+ maxw (ekp--dp-ctx-emerg-st ctx))
            end-with-hyphenp unhyph-minw)))

(defun ekp--dp-score-candidate
    (ctx i k lw ideal single-box is-last end-with-hyphenp
         prev-fitness prev-hyphen-count)
  "Score feasible line I..K in CTX; return [DEM ADJ GAPS FITNESS HYPH]."
  (let ((adjustment (- lw ideal))
        (allow-emerg (ekp--dp-ctx-emerg-p ctx))
        (emerg-st (ekp--dp-ctx-emerg-st ctx)))
    (cond
     (is-last
      (let* ((fill-ratio (/ (float ideal) lw))
             (badness (if (< fill-ratio ekp-last-line-min-ratio)
                          (* ekp-last-line-short-penalty (- 1.0 fill-ratio))
                        0)))
        (vector (expt (+ ekp-line-penalty badness) 2)
                adjustment nil 1 0)))
     (single-box
      (let* ((flex (if (> adjustment 0)
                       (+ (ekp--dp-ctx-extra-st ctx)
                          (if allow-emerg emerg-st 0))
                     0))
             (badness (ekp--compute-badness adjustment flex))
             (penalty (if end-with-hyphenp ekp-hyphen-penalty 0))
             (fitness (ekp--compute-fitness-class adjustment flex))
             (nh (if end-with-hyphenp (1+ prev-hyphen-count) 0)))
        (vector (ekp--compute-demerits badness penalty prev-fitness fitness
                                       end-with-hyphenp prev-hyphen-count)
                adjustment nil fitness nh)))
     (t
      (let* ((line-gaps (ekp--gaps-between (ekp--dp-ctx-para ctx) i k))
             (lcnt (nth 0 line-gaps))
             (mcnt (nth 1 line-gaps))
             (ccnt (nth 2 line-gaps))
             (flex (if (> adjustment 0)
                       (+ (* lcnt (ekp--dp-ctx-lws-st ctx))
                          (* mcnt (ekp--dp-ctx-mws-st ctx))
                          (* ccnt (ekp--dp-ctx-cws-st ctx))
                          (ekp--dp-ctx-extra-st ctx)
                          (if allow-emerg emerg-st 0))
                     (+ (* lcnt (ekp--dp-ctx-lws-sh ctx))
                        (* mcnt (ekp--dp-ctx-mws-sh ctx))
                        (* ccnt (ekp--dp-ctx-cws-sh ctx)))))
             (badness (ekp--compute-badness adjustment flex))
             (fitness (ekp--compute-fitness-class adjustment flex))
             (penalty (if end-with-hyphenp ekp-hyphen-penalty 0))
             (nh (if end-with-hyphenp (1+ prev-hyphen-count) 0)))
        (vector (ekp--compute-demerits badness penalty prev-fitness fitness
                                       end-with-hyphenp prev-hyphen-count)
                adjustment line-gaps fitness nh))))))

;;;; 1D Dynamic Programming

(defsubst ekp--dp-key (line-pixel)
  "Return the complete DP cache signature for LINE-PIXEL."
  (list line-pixel
        ekp-looseness
        ekp-line-penalty
        ekp-hyphen-penalty
        ekp-adjacent-fitness-penalty
        ekp-consecutive-hyphen-penalty
        ekp-last-line-short-penalty
        ekp-last-line-min-ratio
        (ekp--resolved-emergency-stretch-pixel)))

(defun ekp--dp-state-array (length previous stable index initial)
  "Return LENGTH array reusing PREVIOUS INDEX through STABLE."
  (if previous
      (ekp--copy-vector-prefix
       (aref previous index) length (1+ stable) initial)
    (make-vector length initial)))

(defun ekp--dp-first-new-break (para stable)
  "Return PARA's first permitted break after STABLE."
  (let ((breaks (ekp-para-breaks-allowed para))
        (position (1+ stable))
        (end (length (ekp-para-boxes para))))
    (while (and (< position end) (not (aref breaks position)))
      (setq position (1+ position)))
    position))

(defun ekp--dp-line-too-long-p (para start end line-pixel max-pro)
  "Return non-nil when PARA's START..END cannot fit even without a hyphen.
LINE-PIXEL is the measure; MAX-PRO is the maximum possible protrusion."
  (let* ((minimum-prefix (ekp-para-min-prefixs para))
         (glue-ideal (aref (ekp-para-glue-ideals para) start))
         (glue-min (- glue-ideal (aref (ekp-para-glue-shrinks para) start)))
         (raw-ideal (- (aref (ekp-para-ideal-prefixs para) end)
                       (aref (ekp-para-ideal-prefixs para) start)
                       glue-ideal))
         (space-width (ekp--line-stripped-space-pixel
                       raw-ideal start end
                       (ekp-para-lead-spaces para)
                       (ekp-para-trail-spaces para)))
         (unhyph-min (- (aref minimum-prefix end)
                        (aref minimum-prefix start)
                        glue-min space-width))
         (target (+ (if (= start 0)
                        (cdr (ekp--line-spec para 0 line-pixel))
                      line-pixel)
                    max-pro)))
    (> unhyph-min target)))

(defun ekp--dp-reused-start (para stable line-pixel max-pro)
  "Return PARA's earliest state before STABLE reaching LINE-PIXEL's tail.
MAX-PRO is the maximum protrusion width across PARA."
  (let ((end (ekp--dp-first-new-break para stable))
        (low 0)
        (high stable))
    (while (< low high)
      (let ((middle (/ (+ low high) 2)))
        (if (ekp--dp-line-too-long-p para middle end line-pixel max-pro)
            (setq low (1+ middle))
          (setq high middle))))
    low))

(defun ekp--dp-install-artificial
    (candidate k demerits backptrs rests gaps hyphen-counts fitness-classes)
  "Install TeX final-pass CANDIDATE at break K.
Update DEMERITS, BACKPTRS, RESTS, GAPS, HYPHEN-COUNTS, and
FITNESS-CLASSES in place."
  (aset demerits k (aref candidate 0))
  (aset backptrs k (aref candidate 1))
  (aset rests k (aref candidate 2))
  (aset gaps k (aref candidate 3))
  (aset fitness-classes k 0)
  (aset hyphen-counts k
        (if (aref candidate 4) (1+ (aref candidate 5)) 0)))

(defun ekp--dp-trace-breaks (backptrs n)
  "Trace optimal break points back from N using the BACKPTRS array."
  (let ((breaks (list n))
        (index n))
    (while (> index 0)
      (let ((prev (aref backptrs index)))
        (if prev
            (progn (when (> prev 0) (push prev breaks))
                   (setq index prev))
          (setq index (1- index)))))
    breaks))

(defun ekp--dp-relax-1d (ctx tables i k target-width)
  "Relax 1D DP transition I..K at TARGET-WIDTH in CTX and TABLES.
Return nil to stop extending line I, or non-nil to continue."
  (let* ((n (ekp--dp-ctx-n ctx))
         (allow-emerg (ekp--dp-ctx-emerg-p ctx))
         (is-last (= k n))
         (single-box (= k (1+ i)))
         (metrics (ekp--dp-span-metrics ctx i k target-width))
         (lw (aref metrics 0))
         (ideal (aref metrics 1))
         (minw (aref metrics 2))
         (eff-maxw (aref metrics 3))
         (hyph-p (aref metrics 4))
         (unhyph-minw (aref metrics 5))
         (demerits (aref tables 1))
         (prev-dem (aref demerits i))
         (prev-hc (aref (aref tables 4) i))
         (prev-fit (aref (aref tables 5) i))
         (artificial (aref tables 6))
         (surviving (aref tables 7)))
    (cond
     ((or (> minw lw) (and is-last (> ideal lw)))
      (if (or is-last
              (> unhyph-minw (+ target-width (ekp--dp-ctx-max-pro ctx))))
          (progn
            (when allow-emerg
              (let ((cur (aref artificial k)))
                (when (or (null cur) (< prev-dem (aref cur 0)))
                  (aset artificial k
                        (vector prev-dem i (- lw ideal)
                                (unless single-box
                                  (ekp--gaps-between
                                   (ekp--dp-ctx-para ctx) i k))
                                hyph-p prev-hc)))))
            nil)
        (when allow-emerg (aset surviving k t))
        t))
     ((or (<= minw lw eff-maxw) (and is-last (<= ideal lw)))
      (when allow-emerg (aset surviving k t))
      (let* ((scored (ekp--dp-score-candidate
                      ctx i k lw ideal single-box is-last hyph-p
                      prev-fit prev-hc))
             (total (+ prev-dem (aref scored 0))))
        (when (or (null (aref demerits k)) (< total (aref demerits k)))
          (aset demerits k total)
          (aset (aref tables 0) k i)
          (aset (aref tables 2) k (aref scored 1))
          (aset (aref tables 3) k (aref scored 2))
          (aset (aref tables 5) k (aref scored 3))
          (aset (aref tables 4) k (aref scored 4))))
      t)
     (t
      (when allow-emerg (aset surviving k t))
      t))))

(defun ekp--dp-run-1d
    (para line-pixel allow-emergency &optional previous-state stable-end)
  "Run one strict (or emergency-permitting) 1D K-P DP pass over PARA.
Returns the dp-result plist, or nil when the paragraph end is
unreachable.  PREVIOUS-STATE may reuse exact states through STABLE-END."
  (let* ((ctx (ekp--dp-make-ctx para allow-emergency))
         (n (ekp--dp-ctx-n ctx))
         (reuse (and previous-state stable-end
                     (eq (aref previous-state 6) allow-emergency)))
         (breaks-ok (ekp--dp-ctx-breaks-ok ctx))
         (raw-stable (if reuse (min stable-end n) 0))
         (stable (if (and reuse (> raw-stable 0) (< raw-stable n)
                          (not (eq (not (null (aref breaks-ok raw-stable)))
                                   (not (null (aref (aref previous-state 1)
                                                    raw-stable))))))
                     (1- raw-stable)
                   raw-stable))
         (reused (and reuse previous-state))
         (first-w (cdr (ekp--line-spec para 0 line-pixel)))
         (backptrs (ekp--dp-state-array (1+ n) reused stable 0 nil))
         (demerits (ekp--dp-state-array (1+ n) reused stable 1 nil))
         (rests (ekp--dp-state-array (1+ n) reused stable 2 nil))
         (gaps (ekp--dp-state-array (1+ n) reused stable 3 nil))
         (hcounts (ekp--dp-state-array (1+ n) reused stable 4 0))
         (fits (ekp--dp-state-array (1+ n) reused stable 5 1))
         (artificial (and allow-emergency (make-vector (1+ n) nil)))
         (surviving (and allow-emergency (make-bool-vector (1+ n) nil)))
         (tables (vector backptrs demerits rests gaps hcounts fits
                         artificial surviving))
         (iter-start (if reuse
                         (ekp--dp-reused-start
                          para stable line-pixel (ekp--dp-ctx-max-pro ctx))
                       0)))
    (aset demerits 0 0.0)
    (cl-loop for i from iter-start below n do
      (when (and allow-emergency (null (aref demerits i))
                 (not (aref surviving i)) (aref artificial i))
        (ekp--dp-install-artificial
         (aref artificial i) i demerits backptrs rests gaps hcounts fits))
      (when (aref demerits i)
        (let ((target (if (= i 0) first-w line-pixel))
              (k (if (and reuse (< i stable)) (1+ stable) (1+ i)))
              (keep-going t))
          (while (and keep-going (<= k n))
            (when (or (= k n) (aref breaks-ok k))
              (setq keep-going (ekp--dp-relax-1d ctx tables i k target)))
            (setq k (1+ k))))))
    (when (and allow-emergency (null (aref demerits n))
               (not (aref surviving n)) (aref artificial n))
      (ekp--dp-install-artificial
       (aref artificial n) n demerits backptrs rests gaps hcounts fits))
    (when (aref demerits n)
      (let ((breaks (ekp--dp-trace-breaks backptrs n)))
        (list :rests (mapcar (lambda (b) (aref rests b)) breaks)
              :gaps (mapcar (lambda (b) (aref gaps b)) breaks)
              :breaks breaks
              :cost (aref demerits n)
              :line-count (length breaks)
              :state (vector backptrs demerits rests gaps
                             hcounts fits allow-emergency))))))

;;;; 2D Looseness & Parshape Dynamic Programming

(defun ekp--dp-loose-install-artificial (candidate k states counts-at)
  "Install TeX final-pass CANDIDATE at loose-DP break K.
Update the STATES table and COUNTS-AT index in place."
  (let* ((lines (1+ (aref candidate 2)))
         (key (cons k lines)))
    (unless (gethash key states)
      (push lines (aref counts-at k))
      (puthash key
               (vector (aref candidate 0)
                       (aref candidate 1)
                       0
                       (if (aref candidate 5)
                           (1+ (aref candidate 6)) 0)
                       (aref candidate 3)
                       (aref candidate 4))
               states))))

(defun ekp--dp-loose-relax (states counts-at k lines i prev-dem scored)
  "Relax state (K . LINES) with SCORED vector from position I."
  (let* ((key (cons k lines))
         (total (+ prev-dem (aref scored 0)))
         (existing (gethash key states)))
    (when (or (null existing) (< total (aref existing 0)))
      (unless existing
        (push lines (aref counts-at k)))
      (puthash key (vector total i (aref scored 3) (aref scored 4)
                           (aref scored 1) (aref scored 2))
               states))))

(defun ekp--dp-relax-loose (ctx state-bag i lc st k target-width)
  "Relax 2D DP transition (I, LC) -> (K, LC+1) at TARGET-WIDTH.
Return nil to stop extending line I, or non-nil to continue."
  (let* ((n (ekp--dp-ctx-n ctx))
         (allow-emerg (ekp--dp-ctx-emerg-p ctx))
         (is-last (= k n))
         (single-box (= k (1+ i)))
         (metrics (ekp--dp-span-metrics ctx i k target-width))
         (lw (aref metrics 0))
         (ideal (aref metrics 1))
         (minw (aref metrics 2))
         (eff-maxw (aref metrics 3))
         (hyph-p (aref metrics 4))
         (unhyph-minw (aref metrics 5))
         (prev-dem (aref st 0))
         (prev-fit (aref st 2))
         (prev-hc (aref st 3))
         (states (aref state-bag 0))
         (counts-at (aref state-bag 1))
         (artificial (aref state-bag 2))
         (surviving (aref state-bag 3)))
    (cond
     ((or (> minw lw) (and is-last (> ideal lw)))
      (if (or is-last
              (> unhyph-minw (+ target-width (ekp--dp-ctx-max-pro ctx))))
          (progn
            (when allow-emerg
              (let ((cur (aref artificial k)))
                (when (or (null cur) (< prev-dem (aref cur 0)))
                  (aset artificial k
                        (vector prev-dem i lc (- lw ideal)
                                (unless single-box
                                  (ekp--gaps-between
                                   (ekp--dp-ctx-para ctx) i k))
                                hyph-p prev-hc)))))
            nil)
        (when allow-emerg (aset surviving k t))
        t))
     ((or (<= minw lw eff-maxw) (and is-last (<= ideal lw)))
      (when allow-emerg (aset surviving k t))
      (let ((scored (ekp--dp-score-candidate
                     ctx i k lw ideal single-box is-last hyph-p
                     prev-fit prev-hc)))
        (ekp--dp-loose-relax
         states counts-at k (1+ lc) i prev-dem scored))
      t)
     (t
      (when allow-emerg (aset surviving k t))
      t))))

(defun ekp--dp-loose-select-final (states counts-at n)
  "Select final 2D DP state at N closest to optimal plus `ekp-looseness'."
  (when-let* ((end-counts (aref counts-at n)))
    (let (optimal-count optimal-dem)
      (dolist (c end-counts)
        (let ((dem (aref (gethash (cons n c) states) 0)))
          (when (or (null optimal-dem) (< dem optimal-dem))
            (setq optimal-dem dem optimal-count c))))
      (let* ((target (+ optimal-count ekp-looseness))
             best-count best-diff best-dem)
        (dolist (c end-counts)
          (let ((diff (abs (- c target)))
                (dem (aref (gethash (cons n c) states) 0)))
            (when (or (null best-count)
                      (< diff best-diff)
                      (and (= diff best-diff) (< dem best-dem)))
              (setq best-count c best-diff diff best-dem dem))))
        (let (breaks lines-rests lines-gaps (pos n) (lc best-count))
          (while (> pos 0)
            (let ((st (gethash (cons pos lc) states)))
              (push pos breaks)
              (push (aref st 4) lines-rests)
              (push (aref st 5) lines-gaps)
              (setq pos (or (aref st 1) 0)
                    lc (1- lc))))
          (list :rests lines-rests
                :gaps lines-gaps
                :breaks breaks
                :cost best-dem
                :line-count (length breaks)))))))

(defun ekp--dp-run-loose (para line-pixel allow-emergency)
  "Run one (position × line-count) DP pass over PARA at LINE-PIXEL."
  (let* ((ctx (ekp--dp-make-ctx para allow-emergency))
         (n (ekp--dp-ctx-n ctx))
         (breaks-ok (ekp--dp-ctx-breaks-ok ctx))
         (states (make-hash-table :test 'equal :size (* 4 (1+ n))))
         (counts-at (make-vector (1+ n) nil))
         (artificial (and allow-emergency (make-vector (1+ n) nil)))
         (surviving (and allow-emergency (make-bool-vector (1+ n) nil)))
         (state-bag (vector states counts-at artificial surviving)))
    (puthash (cons 0 0) (vector 0.0 nil 1 0 nil nil) states)
    (push 0 (aref counts-at 0))
    (dotimes (i n)
      (when (and allow-emergency (null (aref counts-at i))
                 (not (aref surviving i)) (aref artificial i))
        (ekp--dp-loose-install-artificial
         (aref artificial i) i states counts-at))
      (dolist (lc (aref counts-at i))
        (let ((st (gethash (cons i lc) states))
              (target (cdr (ekp--line-spec para lc line-pixel)))
              (k (1+ i))
              (keep-going t))
          (while (and keep-going (<= k n))
            (when (or (= k n) (aref breaks-ok k))
              (setq keep-going
                    (ekp--dp-relax-loose ctx state-bag i lc st k target)))
            (setq k (1+ k))))))
    (when (and allow-emergency (null (aref counts-at n))
               (not (aref surviving n)) (aref artificial n))
      (ekp--dp-loose-install-artificial
       (aref artificial n) n states counts-at))
    (ekp--dp-loose-select-final states counts-at n)))

(defconst ekp--dp-cache-limit 64
  "Maximum number of width/setting entries kept in one `ekp-para' dp-cache.")

(defun ekp--dp-cache-put (para line-pixel value)
  "Store DP VALUE at LINE-PIXEL in PARA's bounded dp-cache and return VALUE."
  (let ((cache (ekp-para-dp-cache para)))
    (when (>= (hash-table-count cache) ekp--dp-cache-limit)
      (clrhash cache))
    (puthash (ekp--dp-key line-pixel) value cache)))

(defun ekp--dp-cache-elisp-loose (para line-pixel)
  "Run 2D DP over PARA at LINE-PIXEL and cache its result."
  (let ((dp-result (or (ekp--dp-run-loose para line-pixel nil)
                       (ekp--dp-run-loose para line-pixel t))))
    (ekp--dp-cache-put para line-pixel dp-result)))

(defun ekp--dp-cache-elisp (para line-pixel)
  "Return and cache the pure-Elisp dp-result plist for PARA at LINE-PIXEL."
  (if (or (/= ekp-looseness 0) ekp-parshape)
      (ekp--dp-cache-elisp-loose para line-pixel)
    (let ((dp-result (or (ekp--dp-run-1d para line-pixel nil)
                         (ekp--dp-run-1d para line-pixel t))))
      (ekp--dp-cache-put para line-pixel dp-result))))

;;;; DP Dispatch and C Module Integration

(defun ekp--dp-get-cached (para line-pixel)
  "Get cached DP result from PARA for LINE-PIXEL, or nil."
  (gethash (ekp--dp-key line-pixel) (ekp-para-dp-cache para)))

(defun ekp--c-module-ready-p ()
  "Return non-nil when the loaded C module exposes the DP entry point."
  (and ekp-c-module-loaded
       (fboundp 'ekp-c-break-with-arrays)))

(defun ekp--c-available-p ()
  "Return non-nil when the C module can be used for ordinary DP."
  (and ekp-use-c-module
       (ekp--c-module-ready-p)
       (= ekp-looseness 0)
       (not ekp-parshape)))

(defun ekp--c-append-available-p ()
  "Return non-nil when live append may use the native 1D DP path."
  (and (= ekp-looseness 0)
       (not ekp-parshape)
       (or (ekp--c-available-p)
           (and ekp--allow-native-live-append
                (bound-and-true-p ekp-auto-justify-native-append)
                (ekp--c-module-ready-p)))))

(defun ekp--c-sync-params ()
  "Push current K-P penalty settings to the C module."
  (when (fboundp 'ekp-c-set-penalties)
    (ekp-c-set-penalties ekp-line-penalty
                         ekp-hyphen-penalty
                         ekp-adjacent-fitness-penalty
                         (float ekp-last-line-min-ratio)
                         ekp-consecutive-hyphen-penalty
                         (float ekp-last-line-short-penalty)
                         (if (eq ekp-alignment 'justify)
                             0
                           (ekp--ragged-extra-stretch))
                         (ekp--resolved-emergency-stretch-pixel))))

(defun ekp--lines-data-from-breaks (para line-pixel breaks)
  "Compute (RESTS . GAPS) lists for BREAKS of PARA at LINE-PIXEL."
  (let ((start 0) (idx 0) rests gapss)
    (dolist (end breaks)
      (push (- (+ (cdr (ekp--line-spec para idx line-pixel))
                  (ekp--line-edge-release para start end))
               (ekp--line-ideal-pixel para start end))
            rests)
      (push (if (or (= end (1+ start))
                    (= end (length (ekp-para-boxes para))))
                nil
              (ekp--gaps-between para start end))
            gapss)
      (setq start end
            idx (1+ idx)))
    (cons (nreverse rests) (nreverse gapss))))

(defun ekp--store-c-result (para line-pixel breaks cost)
  "Store C-module (BREAKS, COST) for LINE-PIXEL in PARA's dp-cache."
  (let* ((data (ekp--lines-data-from-breaks para line-pixel breaks))
         (dp-result (list :rests (car data)
                          :gaps (cdr data)
                          :breaks breaks
                          :cost cost
                          :line-count (length breaks))))
    (ekp--dp-cache-put para line-pixel dp-result)))

(defun ekp--c-breaks-valid-p (para breaks)
  "Return non-nil when BREAKS are in range and increasing for PARA."
  (and (proper-list-p breaks)
       (let ((limit (length (ekp-para-boxes para)))
             (previous 0)
             (valid t))
         (dolist (break breaks)
           (unless (and (integerp break) (< previous break) (<= break limit))
             (setq valid nil))
           (when (integerp break)
             (setq previous break)))
         (and valid (= previous limit)))))

(defun ekp--signal-backend-contract-error (detail result)
  "Signal an explicit backend contract error for DETAIL and RESULT."
  (signal 'ekp-backend-contract-error (list detail result)))

(defun ekp--valid-c-result-or-signal (para result)
  "Return (BREAKS . COST), :fallback, or signal for PARA C RESULT."
  (cond
   ((null result) :fallback)
   ((not (consp result))
    (ekp--signal-backend-contract-error 'malformed-result result))
   ((null (car result)) :fallback)
   ((not (numberp (cdr result)))
    (ekp--signal-backend-contract-error 'nonnumeric-cost result))
   ((not (ekp--c-breaks-valid-p para (car result)))
    (ekp--signal-backend-contract-error 'malformed-breaks result))
   (t result)))

(defun ekp--prepare-para-for-c (para line-pixel)
  "Prepare PARA at LINE-PIXEL as a 15-element vector for the C batch API."
  (vector (ekp-para-ideal-prefixs para)
          (ekp-para-min-prefixs para)
          (ekp-para-max-prefixs para)
          (ekp-para-glue-ideals para)
          (ekp-para-glue-shrinks para)
          (ekp-para-glue-stretches para)
          (ekp-para-hyphen-positions para)
          (ekp-para-hyphen-pixel para)
          line-pixel
          (ekp-para-lead-spaces para)
          (ekp-para-trail-spaces para)
          (ekp-para-forbidden-positions para)
          (ekp-para-tail-protrudes para)
          (ekp-para-hyphen-protrude para)
          (cdr (ekp--line-spec para 0 line-pixel))))

(defun ekp--dp-cache-via-c (para line-pixel)
  "Compute breaks at LINE-PIXEL using the C module and PARA's arrays."
  (ekp--c-sync-params)
  (let* ((result (ekp-c-break-with-arrays
                  (ekp-para-ideal-prefixs para)
                  (ekp-para-min-prefixs para)
                  (ekp-para-max-prefixs para)
                  (ekp-para-glue-ideals para)
                  (ekp-para-glue-shrinks para)
                  (ekp-para-glue-stretches para)
                  (ekp-para-hyphen-positions para)
                  (ekp-para-hyphen-pixel para)
                  line-pixel
                  (ekp-para-lead-spaces para)
                  (ekp-para-trail-spaces para)
                  (ekp-para-forbidden-positions para)
                  (ekp-para-tail-protrudes para)
                  (ekp-para-hyphen-protrude para)
                  (cdr (ekp--line-spec para 0 line-pixel))))
         (checked (ekp--valid-c-result-or-signal para result)))
    (if (eq checked :fallback)
        (ekp--dp-cache-elisp para line-pixel)
      (ekp--store-c-result para line-pixel (car checked) (cdr checked)))))

(defun ekp--dp-cache-para (para line-pixel)
  "Return PARA's DP result at LINE-PIXEL, computing it when absent."
  (or (ekp--dp-get-cached para line-pixel)
      (if (ekp--c-available-p)
          (ekp--dp-cache-via-c para line-pixel)
        (ekp--dp-cache-elisp para line-pixel))))

(defun ekp--dp-cache-append (para previous stable line-pixel)
  "Compute PARA at LINE-PIXEL reusing PREVIOUS states through STABLE."
  (if (ekp--c-append-available-p)
      (ekp--dp-cache-via-c para line-pixel)
    (let* ((old (ekp--dp-get-cached previous line-pixel))
           (state (and old (plist-get old :state)))
           (result
            (if (and state (not (aref state 6)))
                (or (ekp--dp-run-1d para line-pixel nil state stable)
                    (ekp--dp-run-1d para line-pixel t))
              (or (ekp--dp-run-1d para line-pixel nil)
                  (ekp--dp-run-1d para line-pixel t)))))
      (ekp--dp-cache-put para line-pixel result))))

(defun ekp--dp-cache-batch (strings line-pixel)
  "Compute DP at LINE-PIXEL for multiple STRINGS via the C batch API."
  (let* ((ekp--policy-measure line-pixel)
         (paras (mapcar #'ekp--get-para strings))
         (needs-compute '())
         (results (make-vector (length strings) nil)))
    (cl-loop for para in paras
             for i from 0
             for cached = (ekp--dp-get-cached para line-pixel)
             do (if cached
                    (aset results i cached)
                  (push (cons i para) needs-compute)))
    (if (null needs-compute)
        (append results nil)
      (ekp--c-sync-params)
      (let* ((needs-compute (nreverse needs-compute))
             (batch-input
              (vconcat
               (mapcar (lambda (ip)
                         (ekp--prepare-para-for-c (cdr ip) line-pixel))
                       needs-compute)))
             (batch-results (ekp-c-break-batch batch-input)))
        (when (and batch-results
                   (or (not (vectorp batch-results))
                       (/= (length batch-results) (length needs-compute))))
          (ekp--signal-backend-contract-error
           'malformed-batch-results batch-results))
        (cl-loop for ip in needs-compute
                 for j from 0
                 for idx = (car ip)
                 for para = (cdr ip)
                 for res = (and batch-results (aref batch-results j))
                 for checked = (ekp--valid-c-result-or-signal para res)
                 do (aset results idx
                          (if (eq checked :fallback)
                              (ekp--dp-cache-elisp para line-pixel)
                            (ekp--store-c-result para line-pixel
                                                 (car checked)
                                                 (cdr checked))))))
      (append results nil))))

(defun ekp--dp-cache (string line-pixel)
  "Compute optimal line breaks for STRING at LINE-PIXEL width."
  (let ((ekp--policy-measure line-pixel))
    (ekp--dp-cache-para (ekp--get-para string) line-pixel)))

(defun ekp--dp-data (string line-pixel &optional key)
  "Return the dp cache plist for STRING at LINE-PIXEL, or KEY within it."
  (let ((data (ekp--dp-cache string line-pixel)))
    (if key (plist-get data key) data)))

(defun ekp--total-cost (string line-pixel)
  "Return the total demerits of the K-P solution for STRING at LINE-PIXEL."
  (ekp--dp-data string line-pixel :cost))

(provide 'ekp-dp)

;;; ekp-dp.el ends here
