;;; etaf-text-metrics-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported public APIs, edge cases, and zero-leak lifecycle for
;; `etaf-text-metrics'.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf-text-metrics)

(ert-deftest etaf-text-metrics-test-buffer-locals-canonical ()
  "Canonical display-metric buffer-locals cover Ebox and EKP variables."
  (let ((locals (etaf-text-metrics-buffer-locals)))
    (should (listp locals))
    (dolist (var '(face-remapping-alist
                   text-scale-mode-amount
                   buffer-face-mode-face
                   buffer-display-table
                   overline-margin
                   line-spacing
                   tab-width
                   default-text-properties
                   char-property-alias-alist
                   bidi-paragraph-direction))
      (should (memq var locals)))
    ;; Mutating returned copy must not corrupt subsequent reads.
    (setcar locals 'mutated-sentinel)
    (should-not (memq 'mutated-sentinel (etaf-text-metrics-buffer-locals)))))

(ert-deftest etaf-text-metrics-test-string-pixel-width-and-size ()
  "Pixel width and size measure empty, ASCII, CJK, and buffer-local context."
  (should (= 0 (etaf-text-metrics-string-pixel-width "")))
  (let ((empty-size (etaf-text-metrics-string-pixel-size "")))
    (should (consp empty-size))
    (should (= 0 (car empty-size)))
    (should (>= (cdr empty-size) 0)))
  (let* ((ascii-w (etaf-text-metrics-string-pixel-width "hello"))
         (cjk-w (etaf-text-metrics-string-pixel-width "你好"))
         (size (etaf-text-metrics-string-pixel-size "hello")))
    (should (> ascii-w 0))
    (should (> cjk-w 0))
    (should (= (car size) ascii-w))
    (should (> (cdr size) 0)))
  ;; Explicit buffer and buffer-local tab-width affect measurement cleanly.
  (with-temp-buffer
    (setq-local tab-width 8)
    (let ((w8 (etaf-text-metrics-string-pixel-width "\t" (current-buffer)))
          (s8 (etaf-text-metrics-string-pixel-size "\t" (current-buffer))))
      (setq-local tab-width 2)
      (let ((w2 (etaf-text-metrics-string-pixel-width "\t" (current-buffer)))
            (s2 (etaf-text-metrics-string-pixel-size "\t" (current-buffer))))
        (should (> w8 w2))
        (should (= (car s8) w8))
        (should (= (car s2) w2))))
    ;; Custom buffer-display-table is honored identically by width and size.
    (let ((dt (make-display-table)))
      (aset dt ?a [?x ?x ?x])
      (setq-local buffer-display-table dt)
      (let ((dw (etaf-text-metrics-string-pixel-width "a" (current-buffer)))
            (ds (etaf-text-metrics-string-pixel-size "a" (current-buffer)))
            (w3 (etaf-text-metrics-string-pixel-width "xxx")))
        (should (= dw w3))
        (should (= (car ds) dw)))))
  ;; Invalid inputs signal cleanly.
  (should-error (etaf-text-metrics-string-pixel-width 42)
                :type 'wrong-type-argument)
  (should-error (etaf-text-metrics-string-pixel-size 42)
                :type 'wrong-type-argument)
  (let ((dead (generate-new-buffer " *etaf-tm-dead*")))
    (kill-buffer dead)
    (should-error (etaf-text-metrics-string-pixel-width "a" dead))))

(ert-deftest etaf-text-metrics-test-cjk-and-fullwidth-punct ()
  "CJK ideograph/kana/hangul and fullwidth punctuation predicates."
  (dolist (ch (list ?汉 ?中 ?あ ?ア ?한 ?。 ?、 ?！ ?Ａ ?𠀀))
    (should (etaf-text-metrics-cjk-char-p ch)))
  (dolist (ch (list ?a ?Z ?0 ?\s ?. ?é #x00A0 ?Ω ?Ж))
    (should-not (etaf-text-metrics-cjk-char-p ch)))
  (dolist (ch (list ?。 ?、 ?「 ?」 ?《 ?》 ?！ ?？ ?， ?． ?（ ?） ?～))
    (should (etaf-text-metrics-cjk-fullwidth-punct-p ch)))
  ;; Fullwidth alphanumerics, ideographic space, ASCII punct, and CJK words excluded.
  (dolist (ch (list ?Ａ ?Ｚ ?ａ ?ｚ ?０ ?９ ?\u3000 ?. ?, ?! ?汉 ?あ))
    (should-not (etaf-text-metrics-cjk-fullwidth-punct-p ch))))

(ert-deftest etaf-text-metrics-test-kinsoku-predicates ()
  "Kinsoku no-start and no-end predicates cover both Ebox and EKP sets."
  (dolist (ch (string-to-list
               "!%),.:;?]}¢°’”‰′″℃、。〉》」』】〕〗〙〛〜〞ゝゞ・ヽヾ！％），．：；？］｝｡｣､･…‥ー—»›·"))
    (should (etaf-text-metrics-kinsoku-no-start-p ch)))
  (dolist (ch (list ?a ?中 ?「 ?《 ?\( ?\[ ?\s ?\u3000))
    (should-not (etaf-text-metrics-kinsoku-no-start-p ch)))
  (dolist (ch (string-to-list "$([{£¥‘“〈《「『【〔〖〘〚〝（［｛｢«‹"))
    (should (etaf-text-metrics-kinsoku-no-end-p ch)))
  (dolist (ch (list ?a ?中 ?。 ?」 ?\) ?\] ?\s))
    (should-not (etaf-text-metrics-kinsoku-no-end-p ch))))

(ert-deftest etaf-text-metrics-test-grapheme-clustering ()
  "Grapheme cluster boundaries handle ASCII, combining marks, flags, and ZWJ."
  (should (= 1 (etaf-text-metrics-cluster-end "abc" 0 3)))
  ;; Combining acute accent attaches to base letter.
  (let ((s (concat "e" (string #x0301) "x")))
    (should (etaf-text-metrics-extension-char-p #x0301))
    (should (= 2 (etaf-text-metrics-cluster-end s 0 (length s))))
    (should (= 3 (etaf-text-metrics-cluster-end s 2 (length s)))))
  ;; Regional indicator pair forms one flag cluster.
  (let ((flag (concat (string #x1F1FA #x1F1F8) "a")))
    (should (etaf-text-metrics-regional-indicator-p #x1F1FA))
    (should-not (etaf-text-metrics-regional-indicator-p ?A))
    (should (= 2 (etaf-text-metrics-cluster-end flag 0 (length flag)))))
  ;; ZWJ emoji sequence stays in one cluster.
  (let ((family (concat (string #x1F469 #x200D #x1F467) "z")))
    (should (etaf-text-metrics-extension-char-p #x200D))
    (should (= 3 (etaf-text-metrics-cluster-end family 0 (length family)))))
  ;; Degenerate empty range returns end cleanly.
  (should (= 2 (etaf-text-metrics-cluster-end "abc" 2 2))))

(ert-deftest etaf-text-metrics-test-zero-width-attaching ()
  "Zero-width attaching includes combining/joining chars, not U+200B."
  (dolist (ch '(#x0301 #x200C #x200D #x034F #x2060 #xFEFF #xFE0F #xE0100))
    (should (etaf-text-metrics-zero-width-attaching-p ch)))
  (dolist (ch (list #x200B ?\s ?a ?中))
    (should-not (etaf-text-metrics-zero-width-attaching-p ch))))

(ert-deftest etaf-text-metrics-test-window-usable-width ()
  "Usable window width is a non-negative integer bounded by body width."
  (let* ((win (selected-window))
         (body (window-body-width win t))
         (usable (etaf-text-metrics-window-usable-width win))
         (default-usable (etaf-text-metrics-window-usable-width)))
    (should (integerp usable))
    (should (>= usable 0))
    (should (<= usable body))
    (should (= usable default-usable))
    ;; In batch/tty without a right fringe, one char cell is reserved.
    (when (zerop (or (nth 1 (window-fringes win)) 0))
      (should (< usable body)))))

(ert-deftest etaf-text-metrics-test-watch-display-debounce-and-cleanup ()
  "Watcher coalesces events, fires once per debounce window, and cleans up."
  (let ((calls nil)
        (key 'etaf-tm-test-watch-1))
    (unwind-protect
        (progn
          (etaf-text-metrics-watch-display
           key (lambda (reasons) (push reasons calls)) 0.02)
          ;; Trigger multiple hooks within the debounce window.
          (run-hook-with-args 'window-size-change-functions (selected-frame))
          (run-hooks 'text-scale-mode-hook)
          (when (boundp 'enable-theme-functions)
            (run-hook-with-args 'enable-theme-functions 'fake-theme))
          ;; Debounced: must not have fired synchronously.
          (should (null calls))
          (sleep-for 0.06)
          (should (= 1 (length calls)))
          (let ((reasons (car calls)))
            (should (memq 'window-size reasons))
            (should (memq 'text-scale reasons))
            (when (boundp 'enable-theme-functions)
              (should (memq 'theme reasons))))
          ;; Unwatching cancels pending timer before it can fire.
          (run-hooks 'text-scale-mode-hook)
          (should (etaf-text-metrics-unwatch-display key))
          (should-not (etaf-text-metrics-unwatch-display key))
          (sleep-for 0.06)
          (should (= 1 (length calls))))
      (etaf-text-metrics-unwatch-display key))))

(ert-deftest etaf-text-metrics-test-watch-display-validation ()
  "Watcher rejects non-function callbacks and negative debounce delays."
  (should-error (etaf-text-metrics-watch-display 'bad "not-a-fn")
                :type 'wrong-type-argument)
  (should-error (etaf-text-metrics-watch-display 'bad #'ignore -1)
                :type 'wrong-type-argument))

(provide 'etaf-text-metrics-tests)
;;; etaf-text-metrics-tests.el ends here
