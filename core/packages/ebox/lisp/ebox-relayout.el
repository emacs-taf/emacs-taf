;;; ebox-relayout.el --- Incremental partial relayout for stacked boxes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Incremental partial relayout for containers whose constraints have not
;; changed: shifts stacked items in O(sqrt N), applies incremental column
;; insertions and removals, and preserves stationary overlay inner damage.

;;; Code:

(require 'cl-lib)
(require 'ebox-measure)
(require 'ebox-node)
(require 'ebox-node-style)
(require 'ebox-inline)
(require 'ebox-damage)
(require 'ebox-layout)

(defvar ebox--shift nil
  "Cons (UP . DOWN) of line shifts applied by the current partial relayout.")

(defun ebox--note-shift (delta)
  "Accumulate a stack shift of DELTA lines into `ebox--shift'."
  (when (and ebox--shift (/= delta 0))
    (if (< delta 0)
        (setcar ebox--shift (+ (car ebox--shift) delta))
      (setcdr ebox--shift (+ (cdr ebox--shift) delta)))))

(defun ebox--stack-capable-p (_node geo)
  "Return non-nil when GEO's node can absorb child height changes by shifting."
  (ebox-geo-stack geo))

(defun ebox--stack-resize (node geo delta)
  "Grow stack NODE's content by DELTA lines; return nil when it must relayout."
  (or (zerop delta)
      (let* ((key (ebox--constraint node))
             (ch (+ (ebox-geo-ch geo) delta))
             (bh (ebox--resolve-height node geo ch (aref key 2) (aref key 3)))
             (vh (max 0 (- bh (ebox-geo-pt geo) (ebox-geo-pb geo))))
             (old-h (ebox-node-h node)))
        (when (= (ebox-geo-scroll geo) (ebox--resolved-scroll node ch vh))
          (setf (ebox-geo-ch geo) ch
                (ebox-geo-bh geo) bh
                (ebox-geo-vh geo) vh
                (ebox-node-h node) (+ bh (ebox-geo-mt geo) (ebox-geo-mb geo)))
          (when (and (ebox--ctx-record-p) (/= (- (ebox-node-h node) old-h) delta))
            (ebox--damage-whole node old-h))
          t))))

(defun ebox--shift-after (geo item delta)
  "Shift GEO's stacked items after ITEM, or all when ITEM is nil, by DELTA lines."
  (let* ((seq (ebox-geo-items geo))
         (runs (ebox-seq-runs seq))
         (nr (ebox-seq-nr seq))
         (run (and item (ebox--item-run item)))
         (r (if run (ebox--seq-find-run seq run) -1)))
    (when run
      (let ((vec (ebox-run-vec run))
            (i (1+ (ebox--item-pos item)))
            (n (ebox-run-n run)))
        (while (< i n)
          (let ((moved (aref vec i)))
            (if (ebox-para-p moved)
                (setf (ebox-para-y moved) (+ (ebox-para-y moved) delta))
              (setf (ebox-node-y moved) (+ (ebox-node-y moved) delta))))
          (setq i (1+ i)))))
    (setq r (1+ r))
    (while (< r nr)
      (let ((later (aref runs r)))
        (setf (ebox-run-dy later) (+ (ebox-run-dy later) delta)))
      (setq r (1+ r)))))

(defun ebox--stacked-p (geo item)
  "Return non-nil when ITEM is one of GEO's stacked items."
  (let ((run (ebox--item-run item)) (seq (ebox-geo-items geo)))
    (and run (recordp seq)
         (eq (aref (ebox-run-vec run) (ebox--item-pos item)) item)
         (let ((r (ebox--seq-find-run seq run)))
           (and r (eq (aref (ebox-seq-runs seq) r) run))))))

(defun ebox--shift-recorded (recorded start old new)
  "Move RECORDED line damages past an edit of OLD lines to NEW at START."
  (let ((delta (- new old)) (end (+ start old)))
    (dolist (damage recorded recorded)
      (let* ((item (car damage)) (at (nth 2 item)) (lines (nth 3 damage)))
        (cond ((>= at end) (setf (nth 2 item) (+ at delta)))
              ((and (zerop lines) (>= at start)) (setf (nth 2 item) start))
              ((<= (+ at lines) start))
              (t (throw 'fail nil)))))))

(defun ebox--absorb (node geo changed &optional recorded)
  "Absorb CHANGED (ITEM OLD-W OLD-H) height changes in stack NODE."
  (when (ebox--stack-capable-p node geo)
    (let ((cs (ebox-node-cs node)) (delta-total 0))
      (catch 'fail
        (dolist (entry changed)
          (let ((item (car entry)))
            (unless (ebox--stacked-p geo item) (throw 'fail nil))
            (when (and (not (ebox-para-p item))
                       (/= (nth 1 entry) (ebox-node-w item)))
              (if (and (eq (ebox-node-tag node) 'column)
                       (not (memq (ebox-cs-width cs) '(min-content max-content fit-content)))
                       (not (eq (aref (ebox--constraint node) 1) 'shrink)))
                  (setf (ebox-node-x item)
                        (ebox--cross-x item (ebox-geo-cw geo) (ebox-cs-cross cs)))
                (throw 'fail nil)))
            (let ((delta (- (ebox--item-h item) (nth 2 entry))))
              (unless (zerop delta)
                (when recorded
                  (setq recorded
                        (ebox--shift-recorded recorded
                                              (ebox--item-y item)
                                              (nth 2 entry)
                                              (ebox--item-h item))))
                (ebox--shift-after geo item delta)
                (ebox--note-shift delta)
                (setq delta-total (+ delta-total delta))))))
        (dolist (entry changed)
          (when (and (ebox--ctx-record-p) (ebox-para-p (car entry)))
            (ebox--ctx-push-damage
             (list (car entry) 0 (nth 2 entry) (ebox--item-h (car entry))))))
        (ebox--stack-resize node geo delta-total)))))

(defun ebox--content-stable-p (geo kid)
  "Return non-nil when KID's relayout cannot move its siblings in GEO's node."
  (or (not (eq (ebox-geo-kind geo) 'pos))
      (let ((seen (ebox-node-seen kid)))
        (or (null seen) (equal seen (ebox--outer-intrinsic kid (ebox-geo-cw geo)))))))

(defun ebox--prev-stacked (node geo child)
  "Return the stacked item of GEO that CHILD follows, nil when first."
  (let ((prev (ebox--prev-kid child)) found)
    (while (and prev (not found))
      (if (and (ebox-node-layout prev) (not (ebox--abs-p prev)))
          (setq found prev)
        (setq prev (ebox--prev-kid prev))))
    (cond ((null found) nil)
          ((and (eq (ebox-node-parent found) node) (ebox--stacked-p geo found)) found)
          (t 'none))))

(defun ebox--apply-insert-op (node geo child cw cross gap cbh recorded)
  "Apply incremental insert of CHILD into column NODE; return (DELTA . RECORDED)."
  (when (or (not (eq (ebox-node-parent child) node)) (ebox--abs-p child)
            (ebox--inline-p child) (ebox--stacked-p geo child))
    (throw 'fail nil))
  (let* ((items (ebox-geo-items geo))
         (n (ebox-geo-n geo))
         (prev (ebox--prev-stacked node geo child))
         (index (if (eq prev 'none) (throw 'fail nil)
                  (if prev (+ (ebox-run-start (ebox-node-irun prev))
                              (ebox-node-ipos prev) 1)
                    0)))
         (prev (and (ebox-node-p prev) prev))
         (y (if prev (+ (ebox--item-y prev) (ebox--item-h prev) gap) 0)))
    (ebox--layout child cw (if (eq cross 'stretch) 'stretch 'shrink) cbh)
    (setf (ebox-node-irun child) nil
          (ebox-node-x child) (ebox--cross-x child cw cross))
    (let* ((h (ebox-node-h child))
           (extra (if (> n 0) gap 0))
           (delta (+ h extra))
           (run (ebox--seq-insert items index child #'ebox--item-ref)))
      (setf (ebox-node-y child) (- y (ebox-run-dy run))
            (ebox-geo-n geo) (1+ n))
      (ebox--shift-after geo child delta)
      (ebox--note-shift delta)
      (when (ebox--ctx-record-p)
        (let ((start (if prev (- y extra) y)))
          (setq recorded (ebox--shift-recorded recorded start 0 delta))
          (push (list (list 'lines node start) 0 0 delta) recorded)
          (ebox--ctx-push-damage (car recorded))))
      (cons delta recorded))))

(defun ebox--apply-remove-op (node geo child old-h gap recorded)
  "Apply incremental remove of CHILD from column NODE; return (DELTA . RECORDED)."
  (unless (ebox--stacked-p geo child) (throw 'fail nil))
  (let* ((items (ebox-geo-items geo))
         (n (ebox-geo-n geo))
         (run (ebox-node-irun child))
         (index (+ (ebox-run-start run) (ebox-node-ipos child)))
         (old-y (ebox--item-y child))
         (prev (and (> index 0) (ebox--seq-ref items (1- index))))
         (last (= index (1- n)))
         (extra (if (> n 1) gap 0))
         (delta (+ old-h extra))
         (start (if (and last (> index 0)) (- old-y extra) old-y)))
    (ebox--seq-delete items run (ebox-node-ipos child) #'ebox--item-ref)
    (setf (ebox-node-irun child) nil
          (ebox-geo-n geo) (1- n))
    (ebox--shift-after geo prev (- delta))
    (ebox--note-shift (- delta))
    (when (ebox--ctx-record-p)
      (setq recorded (ebox--shift-recorded recorded start delta 0))
      (push (list (list 'lines node start) 0 delta 0) recorded)
      (ebox--ctx-push-damage (car recorded)))
    (cons (- delta) recorded)))

(defun ebox--apply-ops (node geo ops)
  "Apply structural OPS to stack NODE incrementally; nil requests full layout."
  (when (and (eq (ebox-node-tag node) 'column)
             (ebox--stack-capable-p node geo)
             (< (length ops) 64)
             (cl-every (lambda (op) (memq (car op) '(insert remove))) ops))
    (let* ((cs (ebox-node-cs node))
           (cw (ebox-geo-cw geo))
           (cross (ebox-cs-cross cs))
           (gap (or (ebox-geo-gap geo) 0))
           (key (ebox--constraint node))
           (cbh (and key (ebox--definite-height node geo (aref key 2) (aref key 3))))
           (total 0)
           recorded)
      (catch 'fail
        (dolist (op ops)
          (let ((step (pcase op
                        (`(insert ,child)
                         (ebox--apply-insert-op node geo child cw cross gap cbh recorded))
                        (`(remove ,child ,_old-y ,old-h)
                         (ebox--apply-remove-op node geo child old-h gap recorded)))))
            (setq total (+ total (car step))
                  recorded (cdr step))))
        (and (ebox--stack-resize node geo total) (or recorded t))))))

(defun ebox--overlay-inner-safe-p (host node inner)
  "Return non-nil when overlay NODE's INNER damage stays inside its own rows."
  (let* ((top (ebox--item-top-in-root node))
         (bottom (+ top (ebox-node-h node)))
         (limit (ebox-node-h (ebox-node-root host))))
    (cl-every
     (lambda (damage)
       (and (= (nth 2 damage) (nth 3 damage))
            (cl-every
             (lambda (range)
               (and (>= (car range) (max 0 top))
                    (<= (+ (car range) (nth 2 range)) (min limit bottom))))
             (ebox--damage-range damage))))
     inner)))

(defun ebox--relayout-one-overlay (host node reordered moved up down)
  "Relayout overlay NODE on HOST and emit bounded or inner damage."
  (let* ((oy (ebox-node-y node)) (oh (ebox-node-h node))
         (was-placed (ebox-node-placed node))
         (dirty (or reordered (/= 0 (ebox-node-dirty node))))
         (record (ebox--ctx-record-p))
         (saved-dmg (and ebox--ctx (ebox--layout-ctx-damage ebox--ctx)))
         inner changed)
    (when ebox--ctx (setf (ebox--layout-ctx-damage ebox--ctx) nil))
    (unwind-protect
        (progn
          (setq changed (ebox--layout-overlay host node record))
          (setq inner (and ebox--ctx (ebox--layout-ctx-damage ebox--ctx))))
      (when ebox--ctx (setf (ebox--layout-ctx-damage ebox--ctx) saved-dmg)))
    (when (and record
               (or changed dirty (and moved (or was-placed (ebox-node-placed node)))))
      (if (and was-placed (not changed) (not reordered) (not moved)
               (ebox--overlay-inner-safe-p host node inner))
          (ebox--ctx-set-damage (nconc inner (ebox--ctx-damage)))
        (let* ((hgeo (ebox-node-layout host))
               (top (+ (ebox-geo-mt hgeo) (min (+ oy up) (ebox-node-y node))))
               (bottom (+ (ebox-geo-mt hgeo)
                          (max (+ oy oh down) (+ (ebox-node-y node) (ebox-node-h node)))))
               (top (max 0 (min top (ebox-node-h host))))
               (bottom (max top (min bottom (ebox-node-h host)))))
          (when (> bottom top)
            (ebox--ctx-push-damage
             (list (list 'lines host top 'border) 0 (- bottom top) (- bottom top)))))))))

(defun ebox--relayout-overlays (host &optional shift)
  "Relayout HOST's overlays and record damage for those that changed."
  (let* ((moved (and shift (or (/= 0 (car shift)) (/= 0 (cdr shift)))))
         (before (ebox--live-overlays host))
         (after (ebox--ordered-overlays host))
         (reordered (not (cl-every #'eq before after)))
         (up (if moved (car shift) 0))
         (down (if moved (cdr shift) 0)))
    (when (ebox--ctx-record-p)
      (dolist (span (gethash host ebox--vacated))
        (ebox--overlay-damage host (+ (car span) up) (+ (cdr span) (- down up)))))
    (remhash host ebox--vacated)
    (dolist (node after)
      (ebox--relayout-one-overlay host node reordered moved up down))))

(defun ebox--relayout-partial-kid (node geo kid)
  "Relayout one dirty KID of NODE during partial relayout.
Return `full', `nil' (unchanged), or `(ITEM OLD-W OLD-H)'."
  (let* ((flow (eq (ebox-node-tag node) 'box))
         (para (and flow (ebox--inline-p kid) (ebox--para-of geo kid))))
    (cond
     (para
      (let ((oh (ebox-para-h para)))
        (ebox--layout-para para (ebox-para-w para))
        (if (= oh (ebox-para-h para))
            (progn
              (when (ebox--ctx-record-p)
                (ebox--ctx-push-damage (list para 0 oh oh)))
              nil)
          (list para (ebox-para-w para) oh))))
     ((and flow (ebox--inline-p kid)) 'full)
     (t
      (let* ((ow (ebox-node-w kid)) (oh (ebox-node-h kid))
             (key (ebox--constraint kid))
             (nat (and key (aref key 3) (ebox-geo-nat (ebox-node-layout kid)))))
        (if (null key)
            'full
          (let ((need-full nil))
            (when (and (ebox--layout kid (aref key 0) (aref key 1) (aref key 2)
                                     (aref key 3))
                       (aref key 3))
              (let ((new (ebox--stretched-natural kid)))
                (setf (ebox-geo-nat (ebox-node-layout kid)) new)
                (unless (and new nat (= new nat)) (setq need-full t))))
            (cond
             (need-full 'full)
             ((and (= ow (ebox-node-w kid)) (= oh (ebox-node-h kid))) nil)
             (t (list kid ow oh))))))))))

(defun ebox--relayout-partial (node)
  "Relayout NODE's dirty descendants while its constraints are unchanged."
  (let* ((geo (ebox-node-layout node))
         (pre-h (ebox-node-h node))
         (old-bh (ebox-geo-bh geo))
         (saved-dmg (and ebox--ctx (ebox--layout-ctx-damage ebox--ctx)))
         (kids (ebox-node-dkids node))
         (ops (reverse (ebox-node-ops node)))
         (ebox--shift (cons 0 0))
         changed full ops-recorded)
    (setf (ebox-node-dkids node) nil
          (ebox-node-ops node) nil)
    (ebox--uncache node)
    (dolist (kid kids)
      (setf (ebox-node-dirty kid) (logand (ebox-node-dirty kid) (lognot ebox--d-queued))))
    (setf (ebox-node-dirty node) (logand (ebox-node-dirty node) (lognot ebox--d-desc)))
    (when ops
      (let ((res (ebox--apply-ops node geo ops)))
        (if res (setq ops-recorded (and (consp res) res)) (setq full t))))
    (unless full
      (dolist (kid kids)
        (when (and (not full)
                   (eq (ebox-node-parent kid) node)
                   (not (zerop (logand (ebox-node-dirty kid) 15)))
                   (not (ebox--abs-p kid)))
          (if (not (ebox--content-stable-p geo kid))
              (setq full t)
            (let ((step (ebox--relayout-partial-kid node geo kid)))
              (cond ((eq step 'full) (setq full t))
                    (step (push step changed))))))))
    (when (and changed (not full))
      (unless (ebox--absorb node geo (nreverse changed) ops-recorded)
        (setq full t)))
    (if full
        (let ((key (ebox--constraint node)))
          (when ebox--ctx
            (setf (ebox--layout-ctx-damage ebox--ctx) saved-dmg))
          (setf (ebox-node-intr node) nil
                (ebox-node-h node) pre-h
                (ebox-node-dirty node)
                (logior (ebox-node-dirty node) ebox--d-layout))
          (ebox--layout-full node (aref key 0) (aref key 1) (aref key 2) (aref key 3))
          t)
      (ebox--border-damage node geo old-bh)
      (ebox--relayout-overlays node ebox--shift)
      (and (or changed ops) t))))

(setq ebox--relayout-partial-fn #'ebox--relayout-partial)

(provide 'ebox-relayout)

;;; ebox-relayout.el ends here
