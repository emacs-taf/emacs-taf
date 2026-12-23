;;; etaf-gpu-tests.el --- GPU renderer registration, fallback and surface tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'etaf)
(require 'etaf-gpu)

(ert-deftest etaf-gpu-registers-renderers-and-graceful-fallback ()
  "Loading `etaf-gpu' registers `gpu'/`gpu-mock' and degrades to text in batch."
  (should (plist-get (etaf-renderer 'gpu) :init))
  (should (plist-get (etaf-renderer 'gpu) :auto-p))
  (should (plist-get (etaf-renderer 'gpu-mock) :init))
  (let ((buf (generate-new-buffer " *etaf-gpu-opt-test*")))
    (unwind-protect
        (progn
          (should-not (etaf-gpu-available-p buf))
          (should-error
           (etaf-mount buf (etaf-view (box (text "hi"))) '(:renderer bogus))
           :type 'etaf-runtime-error)
          ;; `:renderer auto' and `:renderer gpu' degrade cleanly to text in batch.
          (dolist (rend '(text auto gpu))
            (etaf-mount buf
                        (etaf-view
                         (box :border-radius '(px 8)
                              :opacity 0.9
                              :box-shadow '(:x 0 :y 4 :blur 12 :color "#00000044")
                              :background-gradient '(:angle 135 :from "#1e293b" :to "#0f172a")
                              (text "ETAF GPU Fallback OK")))
                        (list :renderer rend))
            (with-current-buffer buf
              (should (string-match-p "ETAF GPU Fallback OK" (buffer-string)))
              (should-not (etaf-gpu-info buf)))
            (etaf-unmount (etaf-runtime-for-buffer buf))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-gpu-overlay-reuses-surface-incrementally ()
  "Mounting and clearing root overlays in GPU mode reuses the live surface."
  (skip-unless (or (featurep 'egfx) (require 'egfx nil t)))
  (let ((buf (generate-new-buffer " *etaf-gpu-overlay*")))
    (unwind-protect
        (let* ((_ (etaf-mount
                   buf
                   (etaf-view
                    (column :width 'stretch :height 'stretch
                            :bgcolor "#1e2024" :color "#e2e8f0"
                      (box :padding '(px 8) :bgcolor "#272a30" (text "Header Title"))
                      (column :padding '(px 8)
                        (box (text "Track 01"))
                        (box (text "Track 02"))
                        (box (text "Track 03"))
                        (box (text "Track 04"))
                        (box (text "Track 05"))
                        (box (text "Track 06"))
                        (box (text "Track 07"))
                        (box (text "Track 08")))))
                   (list :renderer 'gpu-mock
                         :viewport-width 600
                         :viewport-height 24)))
               (rt (etaf-runtime-for-buffer buf))
               (info0 (etaf-gpu-info buf))
               (items0 (plist-get (plist-get info0 :stats) :items))
               (added-modal 0))
          (should (plist-get info0 :active))
          (should (eq (plist-get info0 :last-mode) 'full))
          (should (= (plist-get info0 :surface-reuses) 0))
          (should (> items0 8))
          ;; Mounting a root overlay preserves the live GPU surface and reconciles deltas.
          (etaf-runtime-set-overlay
           rt 'etaf-surface
           (etaf-view
            (box :position 'absolute :layer 'root
                 :left '(px 24) :top '(lh 2) :width '(px 320) :height '(lh 8)
                 :bgcolor "#111827" :padding '(px 8)
              (column
                (text "Overlay Header")
                (text "Shortcut: r Refresh")
                (text "Shortcut: s Search")))))
          (let* ((info1 (etaf-gpu-info buf))
                 (stats1 (plist-get info1 :stats))
                 (items1 (plist-get stats1 :items))
                 (groups1 (plist-get stats1 :groups))
                 (added-items (- items1 items0))
                 (added-groups (- groups1 (plist-get (plist-get info0 :stats) :groups))))
            (setq added-modal (+ added-items added-groups))
            (should (plist-get info1 :active))
            (should (memq (plist-get info1 :last-mode) '(reconcile incremental)))
            (should (= (plist-get info1 :surface-reuses) 1))
            (should (> added-items 0))
            (should (> added-groups 0))
            (should (>= (plist-get stats1 :gen) 2)))
          ;; Clearing the overlay restores the original root on the same surface.
          (etaf-runtime-clear-overlay rt 'etaf-surface)
          (let* ((info2 (etaf-gpu-info buf))
                 (stats2 (plist-get info2 :stats))
                 (items2 (plist-get stats2 :items)))
            (should (plist-get info2 :active))
            (should (eq (plist-get info2 :last-mode) 'reconcile))
            (should (= (plist-get info2 :surface-reuses) 2))
            (should (= items2 items0))
            (should (= (plist-get info2 :last-ops) (1+ added-modal))))
          ;; Unmounting tears down the preserved GPU surface cleanly.
          (etaf-unmount rt)
          (should-not (etaf-gpu-info buf)))
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf)))))

(ert-deftest etaf-gpu-host-pixel-bounds-returns-nil-without-visible-window ()
  "`etaf-gpu-host-pixel-bounds' returns nil when no live GPU window is visible."
  (let ((buf (generate-new-buffer " *etaf-gpu-bounds*")))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-view (box :ref 'slot (text "Slot")))
                      '(:renderer text :viewport-width 320 :viewport-height 12))
          (should-not (etaf-gpu-host-pixel-bounds (etaf-runtime-for-buffer buf) 'slot)))
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf)))))

(provide 'etaf-gpu-tests)
;;; etaf-gpu-tests.el ends here
