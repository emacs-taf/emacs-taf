;;; ebox-text-metrics.el --- Thin text-metrics adapter over EKP -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Defines the `ebox' customization group and delegates text pixel measurement,
;; CJK/kinsoku punctuation predicates, Unicode grapheme clustering, usable
;; window width calculation, and debounced display-change watching directly to
;; Ring-0 `ekp' public `ekp-text-metrics-*' APIs so both packages share one
;; hidden measurement buffer and one display-watcher hook registry.

;;; Code:

(require 'ekp)

(defgroup ebox nil
  "Pixel-perfect box model renderer."
  :group 'applications)

;;;; CJK, Kinsoku, and Grapheme Clustering

(defalias 'ebox--tm-cjk-char-p #'ekp-text-metrics-cjk-char-p)
(defalias 'ebox--tm-cjk-fullwidth-punct-p #'ekp-text-metrics-cjk-fullwidth-punct-p)
(defalias 'ebox--tm-kinsoku-no-start-p #'ekp-text-metrics-kinsoku-no-start-p)
(defalias 'ebox--tm-kinsoku-no-end-p #'ekp-text-metrics-kinsoku-no-end-p)
(defalias 'ebox--tm-extension-char-p #'ekp-text-metrics-extension-char-p)
(defalias 'ebox--tm-regional-indicator-p #'ekp-text-metrics-regional-indicator-p)
(defalias 'ebox--tm-cluster-end #'ekp-text-metrics-cluster-end)

;;;; Pixel Measurement and Usable Window Width

(defalias 'ebox--tm-buffer-locals #'ekp-text-metrics-buffer-locals)
(defalias 'ebox--tm-string-pixel-width #'ekp-text-metrics-string-pixel-width)
(defalias 'ebox--tm-string-pixel-size #'ekp-text-metrics-string-pixel-size)
(defalias 'ebox--tm-window-usable-width #'ekp-text-metrics-window-usable-width)

;;;; Debounced Display-Change Watcher

(defalias 'ebox--tm-watch-display #'ekp-text-metrics-watch-display)
(defalias 'ebox--tm-unwatch-display #'ekp-text-metrics-unwatch-display)

(provide 'ebox-text-metrics)
;;; ebox-text-metrics.el ends here
