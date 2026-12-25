;;; etaf-ui-virtual-list-tests.el --- Tests for etaf-virtual-list -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Acceptance tests and 5,000-row performance verification for `etaf-ui-virtual-list':
;; O(viewport) rendered Host budget, fixed-height fast path, dynamic height
;; measurement with `:scroll-anchor', keyboard navigation, empty state, and
;; 500 vs 5,000 constant-order mount/scroll benchmark.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)

(defun etaf-vl-tests--text (buffer)
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun etaf-vl-tests--items (count)
  "Build a vector of COUNT synthetic row plists."
  (let ((vec (make-vector count nil)))
    (dotimes (i count vec)
      (aset vec i (list :key i :title (format "Row #%04d" i))))))

(ert-deftest etaf-ui-virtual-list-fixed-height-renders-o-viewport-and-scrolls ()
  "Fixed-height 5,000-row virtual list renders only O(viewport) rows and scrolls smoothly."
  (let* ((buf (generate-new-buffer " *etaf-vl-fixed*"))
         (items (etaf-vl-tests--items 5000))
         (rendered-count 0)
         (scroll-events nil))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (etaf-ui-virtual-list
             :ref 'vl-fixed
             :items items
             :item-key (lambda (it) (plist-get it :key))
             :item-height 1
             :height 20
             :overscan 4
             :on-scroll (lambda (off) (push off scroll-events))
             :render-item (lambda (it _idx _sel)
                            (cl-incf rendered-count)
                            (etaf-node 'box (list :height '(lh 1) :width 'stretch)
                                       (list (etaf-node 'text nil
                                                        (list (plist-get it :title)))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            ;; Initial render MUST be strictly O(viewport + 2*overscan), never 5000!
            (should (<= rendered-count 32))
            (should (string-match-p "Row #0000" (etaf-vl-tests--text buf)))
            (should-not (string-match-p "Row #2500" (etaf-vl-tests--text buf)))
            ;; Jump halfway through 5,000 rows: renders the target slice cleanly.
            (setq rendered-count 0)
            (etaf-scroll-to rt 'vl-fixed 2500)
            (should (<= rendered-count 36))
            (should (string-match-p "Row #2500" (etaf-vl-tests--text buf)))
            (should-not (string-match-p "Row #0000" (etaf-vl-tests--text buf)))
            ;; Jump to end of 5,000 rows: reaches Row #4999 cleanly.
            (setq rendered-count 0)
            (etaf-scroll-to rt 'vl-fixed 'end)
            (should (<= rendered-count 36))
            (should (string-match-p "Row #4999" (etaf-vl-tests--text buf)))
            (should scroll-events)))
      (ignore-errors (etaf-unmount buf))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-virtual-list-dynamic-heights-and-scroll-anchor ()
  "Dynamic-height virtual list measures multi-line rows post-commit and keeps scroll anchored."
  (let* ((buf (generate-new-buffer " *etaf-vl-dyn*"))
         (items (cl-loop for i below 80
                         collect (list :key i
                                       :lines (if (= (% i 3) 0) 3 1)
                                       :title (format "Dyn-%02d" i)))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (etaf-ui-virtual-list
             :ref 'vl-dyn
             :items items
             :item-key (lambda (it) (plist-get it :key))
             :estimate-height 1
             :height 12
             :overscan 3
             :scroll-anchor 'top
             :render-item
             (lambda (it _idx _sel)
               (let ((lines (plist-get it :lines))
                     (title (plist-get it :title)))
                 (etaf-node
                  'column (list :width 'stretch :item-gap '(lh 0))
                  (cl-loop for l below lines
                           collect (etaf-node 'box (list :height '(lh 1) :width 'stretch)
                                              (list (etaf-node
                                                     'text nil
                                                     (list (format "%s-L%d" title l))))))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (should (string-match-p "Dyn-00-L0" (etaf-vl-tests--text buf)))
            (should (string-match-p "Dyn-00-L2" (etaf-vl-tests--text buf)))
            (etaf-scroll-to rt 'vl-dyn 40)
            (should (> (etaf-scroll-offset rt 'vl-dyn) 0))
            (should-not (string-match-p "Dyn-00-L0" (etaf-vl-tests--text buf)))))
      (ignore-errors (etaf-unmount buf))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-virtual-list-keyboard-navigation-and-empty-state ()
  "Virtual list supports keyboard navigation without frame jump and renders empty states."
  (let* ((buf (generate-new-buffer " *etaf-vl-keys*"))
         (items (etaf-ref (etaf-vl-tests--items 60)))
         (selected (etaf-ref 0))
         (activated nil))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (etaf-ui-virtual-list
             :ref 'vl-nav
             :items items
             :item-key (lambda (it) (plist-get it :key))
             :item-height 1
             :height 10
             :overscan 2
             :selected-key selected
             :on-select (lambda (k) (etaf-set-value selected k))
             :on-activate (lambda (k) (setq activated k))
             :empty-label "No rows available"
             :render-item (lambda (it _idx sel)
                            (etaf-node 'box (list :height '(lh 1) :width 'stretch)
                                       (list (etaf-node
                                              'text nil
                                              (list (format "%s%s"
                                                            (if sel "> " "  ")
                                                            (plist-get it :title))))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (etaf-focus rt 'vl-nav)
            (should (string-match-p "> Row #0000" (etaf-vl-tests--text buf)))
            ;; Move down inside visible viewport: selection moves, offset stays 0.
            (with-current-buffer buf
              (let ((cmd (key-binding (kbd "<down>"))))
                (should cmd)
                (call-interactively cmd)))
            (should (eql 1 (etaf-value selected)))
            (should (= 0 (etaf-scroll-offset rt 'vl-nav)))
            ;; Jump to end: selects last item (59) and reveals it.
            (with-current-buffer buf
              (call-interactively (key-binding (kbd "<end>"))))
            (should (eql 59 (etaf-value selected)))
            (should (> (etaf-scroll-offset rt 'vl-nav) 0))
            (should (string-match-p "> Row #0059" (etaf-vl-tests--text buf)))
            ;; Activate current selection with RET.
            (with-current-buffer buf
              (call-interactively (key-binding (kbd "RET"))))
            (should (eql 59 activated))
            ;; Jump back home.
            (with-current-buffer buf
              (call-interactively (key-binding (kbd "<home>"))))
            (should (eql 0 (etaf-value selected)))
            (should (= 0 (etaf-scroll-offset rt 'vl-nav)))
            ;; Empty state renders cleanly when items become nil.
            (etaf-set-value items nil)
            (should (string-match-p "No rows available" (etaf-vl-tests--text buf)))))
      (ignore-errors (etaf-unmount buf))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-virtual-list-5000-rows-constant-order-benchmark ()
  "Mount and scroll cost for 5,000 rows stays O(viewport) compared to 500 rows."
  (cl-labels
      ((measure (n)
         (let* ((buf (generate-new-buffer (format " *etaf-vl-bench-%d*" n)))
                (items (etaf-vl-tests--items n))
                (renders 0))
           (unwind-protect
               (let* ((t0 (float-time))
                      (_ (etaf-mount
                          buf
                          (etaf-view
                           (etaf-ui-virtual-list
                            :ref 'vl-bench
                            :items items
                            :item-key (lambda (it) (plist-get it :key))
                            :item-height 1
                            :height 20
                            :overscan 4
                            :render-item
                            (lambda (it _idx _sel)
                              (cl-incf renders)
                              (etaf-node 'box (list :height '(lh 1) :width 'stretch)
                                         (list (etaf-node 'text nil
                                                          (list (plist-get it :title))))))))))
                      (mount-ms (* 1000.0 (- (float-time) t0)))
                      (init-renders renders)
                      (rt (etaf-runtime-for-buffer buf))
                      (t1 (float-time)))
                 (setq renders 0)
                 (dotimes (step 10)
                   (etaf-scroll-to rt 'vl-bench (* (1+ step) (/ n 12))))
                 (let ((scroll-ms (* 1000.0 (- (float-time) t1))))
                   (list :mount-ms mount-ms :scroll-ms scroll-ms
                         :init-renders init-renders :scroll-renders renders)))
             (ignore-errors (etaf-unmount buf))
             (when (buffer-live-p buf) (kill-buffer buf))))))
    (let ((r500 (measure 500))
          (r5000 (measure 5000)))
      ;; Exact O(viewport) render counts regardless of 10x data growth.
      (should (= (plist-get r500 :init-renders) (plist-get r5000 :init-renders)))
      (should (<= (plist-get r5000 :init-renders) 32))
      ;; 10 large scroll jumps on 5,000 rows must stay well under 2 seconds even in batch.
      (should (< (plist-get r5000 :scroll-ms) 2000.0)))))

(ert-deftest etaf-ui-virtual-list-derived-items-preserve-heights-and-prune-stale-keys ()
  "Derived lists keep off-screen measured heights and prune stale row maps."
  (let* ((buf (generate-new-buffer " *etaf-vl-derived-prune*"))
         (tick (etaf-ref 0))
         (batch-base (etaf-ref 0)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (lambda ()
             (let ((base (etaf-value batch-base))
                   (ver (etaf-value tick)))
               (etaf-view
                (etaf-ui-virtual-list
                 :ref 'vl-stream
                 ;; Fresh `mapcar' list allocated on every render (derived list).
                 :items (mapcar (lambda (offset)
                                  (let ((k (+ base offset)))
                                    (list :key k
                                          :lines (if (< offset 3) 3 1)
                                          :title (format "K%03d-v%d" k ver))))
                                (number-sequence 0 19))
                 :item-key (lambda (it) (plist-get it :key))
                 :estimate-height 1
                 :height 8
                 :overscan 1
                 :scroll-anchor 'top
                 :render-item
                 (lambda (it _idx _sel)
                   (let ((lines (plist-get it :lines))
                         (title (plist-get it :title)))
                     (etaf-node
                      'column (list :width 'stretch :item-gap '(lh 0))
                      (cl-loop for l below lines
                               collect (etaf-node 'box
                                                  (list :height '(lh 1)
                                                        :width 'stretch)
                                                  (list (format "%s-L%d" title l))))))))))))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (find-row-sym
                  (lambda (prefix)
                    (car (cl-find-if
                          (lambda (entry)
                            (and (symbolp (car entry))
                                 (string-prefix-p prefix (symbol-name (car entry)))))
                          (etaf-runtime-host-props-entries rt)))))
                 (k0-sym-initial (funcall find-row-sym "etaf-vlist-row-0")))
            (should k0-sym-initial)
            ;; Scroll past rows 0..2 so those 3-line rows are off-screen above.
            (etaf-scroll-to rt 'vl-stream 12)
            (let ((off-before (etaf-scroll-offset rt 'vl-stream)))
              (should (> off-before 0))
              ;; Re-render with a fresh derived `mapcar' list of the SAME keys:
              ;; off-screen measured heights and surviving row refs stay stable.
              (etaf-set-value tick 1)
              (should (= off-before (etaf-scroll-offset rt 'vl-stream)))
              (should (string-match-p "-v1-L0" (etaf-vl-tests--text buf)))
              ;; Scroll back to top: key 0 still reuses its exact row ref symbol.
              (etaf-scroll-to rt 'vl-stream 0)
              (should (eq k0-sym-initial
                          (funcall find-row-sym "etaf-vlist-row-0"))))
            ;; Now stream 8 disjoint batches of 20 keys (80 rendered keys > 64)
            ;; so stale keys from batch 0 are pruned from heights & row-ref-syms.
            (dolist (next-base '(20 40 60 80 100 120 140 160))
              (etaf-set-value batch-base next-base))
            (should (string-match-p "K160-v1-L0" (etaf-vl-tests--text buf)))
            ;; Re-introducing batch 0 allocates a fresh row-ref symbol for key 0,
            ;; proving stale entries were pruned when map size exceeded limit.
            (etaf-set-value batch-base 0)
            (let ((k0-sym-reintroduced (funcall find-row-sym "etaf-vlist-row-0")))
              (should k0-sym-reintroduced)
              (should-not (eq k0-sym-initial k0-sym-reintroduced)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf)))
        (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-virtual-list-fresh-list-with-eq-elements-skips-rebuild ()
  "Freshly consed derived lists with `eq' elements skip vector/key-table rebuild."
  (let* ((buf (generate-new-buffer " *etaf-vl-eq-fast*"))
         (master (cl-loop for i below 30
                          collect (list :key i :title (format "Song-%02d" i))))
         (tick (etaf-ref 0))
         (replace-first (etaf-ref nil))
         (key-calls 0)
         (key-fn (lambda (it)
                   (cl-incf key-calls)
                   (plist-get it :key))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (lambda ()
             (let* ((_ (etaf-value tick))
                    (rep (etaf-value replace-first))
                    ;; Freshly consed list on every parent render (`copy-sequence').
                    (slice (copy-sequence master)))
               (when rep
                 (setcar slice rep))
               (etaf-view
                (etaf-ui-virtual-list
                 :ref 'vl-eq
                 :items slice
                 :item-key key-fn
                 :item-height 1
                 :height 6
                 :overscan 1
                 :render-item
                 (lambda (it _idx _sel)
                   (etaf-node 'box '(:height (lh 1) :width stretch)
                              (list (plist-get it :title)))))))))
          (should (= key-calls 30))
          (should (string-match-p "Song-00" (etaf-vl-tests--text buf)))
          ;; Re-render with a fresh list whose elements are all `eq' to master:
          ;; zero `:item-key' calls and zero index rebuild!
          (setq key-calls 0)
          (etaf-set-value tick 1)
          (should (= key-calls 0))
          ;; Replacing element 0 triggers full sync and paints the new row.
          (etaf-set-value replace-first '(:key 0 :title "Song-00-Remastered"))
          (should (= key-calls 30))
          (should (string-match-p "Song-00-Remastered" (etaf-vl-tests--text buf))))
      (when-let* ((rt (etaf-runtime-for-buffer buf)))
        (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'etaf-ui-virtual-list-tests)
;;; etaf-ui-virtual-list-tests.el ends here
