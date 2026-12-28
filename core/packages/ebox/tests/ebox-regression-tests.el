;;; ebox-regression-tests.el --- Regression tests for ebox fixes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API regression tests covering relayout fallback, style cache
;; isolation, grid auto tracks, clipping, input shadow cleanup, structural
;; selectors, IME preedit, display switching, flex wrap, hover unmount,
;; scrolling, focus, box-sizing, and schema/metrics contracts.

;;; Code:

(require 'ebox-test-support)

(defvar ns-working-text)

(defun ebox-test--input-shadow-buffers ()
  "Return live hidden input shadow buffers."
  (cl-remove-if-not
   (lambda (buf)
     (string-prefix-p " *ebox-input*" (buffer-name buf)))
   (buffer-list)))

(defun ebox-test--face-attr-anywhere (string attr)
  "Return first non-nil ATTR found in any face plist of STRING."
  (let ((pos 0) (len (length string)) found)
    (while (and (< pos len) (not found))
      (dolist (pl (ebox-test-face-plists (get-text-property pos 'face string)))
        (when (and (not found) (plist-member pl attr))
          (setq found (plist-get pl attr))))
      (setq pos (next-single-property-change pos 'face string len)))
    found))

(defun ebox-test--text-pos-in-buffer (needle)
  "Return start position of NEEDLE in current buffer."
  (save-excursion
    (goto-char (point-min))
    (should (search-forward needle nil t))
    (match-beginning 0)))

;;;; CRIT-12: partial relayout fallback preserves untouched sibling lines

(ert-deftest ebox-relayout-partial-fallback-preserves-sibling-lines ()
  "Fallback from partial ops to full relayout preserves untouched siblings."
  (ebox-test-with-mounted
      (buffer root
              '(column
                (column :id "inner" :width fit-content
                        (box :id "a" (text :id "at" "A"))
                        (box :id "b" (text "B")))
                (box :id "tail" (text "TAIL-1\nTAIL-2")))
              :width 30 :height 20)
    (let ((inner (car (ebox-selector-query root "#inner")))
          (at (car (ebox-selector-query root "#at")))
          (extra (ebox-build '(box :id "extra" (text "EXTRA-1\nEXTRA-2")))))
      ;; Grow via incremental insert while a width change forces full fallback.
      (ebox-with-batch
        (ebox-node-insert inner extra)
        (ebox-node-set-text at "WIDER-LABEL"))
      (should (ebox-test-buffer-matches-render-p root buffer))
      (should (string-match-p "TAIL-1" (ebox-test-buffer-text buffer)))
      (should (string-match-p "TAIL-2" (ebox-test-buffer-text buffer)))
      ;; Shrink via incremental remove while another width change forces fallback.
      (ebox-with-batch
        (ebox-node-remove extra)
        (ebox-node-set-text at "A"))
      (should (ebox-test-buffer-matches-render-p root buffer))
      (should (string-match-p "TAIL-1" (ebox-test-buffer-text buffer)))
      (should (string-match-p "TAIL-2" (ebox-test-buffer-text buffer))))))

;;;; CRIT-13: style cache isolation across scale, display mode, and viewport

(ert-deftest ebox-cs-cache-isolates-scale-display-and-viewport-context ()
  "Computed style cache isolates text scale, GUI/TTY display, and vw units."
  (let ((node-form '(column (box :font-size 1.4 (text "Title"))))
        (vw-form '(box :width (px 20)
                       :border-left ((vw 10) solid "#336699")
                       (text "X"))))
    ;; 1. Text scale remapping does not poison unscaled buffers.
    (let ((base-h nil) (scaled-h nil) (after-h nil))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) 'ns))
                ((symbol-function 'display-graphic-p) (lambda (&optional _f) t)))
        (ebox-clear-cache)
        (with-temp-buffer
          (setq base-h (ebox-test--face-attr-anywhere
                        (ebox-render node-form) :height)))
        (with-temp-buffer
          (setq-local face-remapping-alist '((default (:height 2.0) default)))
          (setq scaled-h (ebox-test--face-attr-anywhere
                          (ebox-render node-form) :height)))
        (with-temp-buffer
          (setq after-h (ebox-test--face-attr-anywhere
                         (ebox-render node-form) :height))))
      (should (integerp base-h))
      (should (integerp scaled-h))
      (should (/= scaled-h base-h))
      (should (= after-h base-h)))
    ;; 2. GUI vs TTY display mode does not cross-poison :font-size weight/height.
    (let (tty-render gui-render tty-again)
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) nil))
                ((symbol-function 'display-graphic-p) (lambda (&optional _f) nil)))
        (setq tty-render (ebox-render node-form)))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) 'ns))
                ((symbol-function 'display-graphic-p) (lambda (&optional _f) t)))
        (setq gui-render (ebox-render node-form)))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) nil))
                ((symbol-function 'display-graphic-p) (lambda (&optional _f) nil)))
        (setq tty-again (ebox-render node-form)))
      (should (eq (ebox-test--face-attr-anywhere tty-render :weight) 'bold))
      (should-not (eq (ebox-test--face-attr-anywhere gui-render :weight) 'bold))
      (should (integerp (ebox-test--face-attr-anywhere gui-render :height)))
      (should (eq (ebox-test--face-attr-anywhere tty-again :weight) 'bold)))
    ;; 3. Viewport-relative vw border width tracks ebox-viewport-width changes.
    (let ((tree (ebox-build vw-form)))
      (let ((ebox-viewport-width 20))
        (ebox-render tree)
        (should (= (plist-get (plist-get (ebox-node-box-metrics tree) :border) :left) 2)))
      (let ((ebox-viewport-width 50))
        (ebox-render tree)
        (should (= (plist-get (plist-get (ebox-node-box-metrics tree) :border) :left) 5)))
      (ebox-clear-cache)
      (let ((ebox-viewport-width 30))
        (ebox-render tree)
        (should (= (plist-get (plist-get (ebox-node-box-metrics tree) :border) :left) 3))))))

;;;; CRIT-14: grid auto columns size to content beside fr tracks

(ert-deftest ebox-grid-auto-column-sizes-to-content-beside-fr ()
  "Grid `auto' columns size to content width instead of collapsing to zero."
  (let* ((tree (ebox-build
                '(grid :width (px 40)
                       :grid-template-columns (auto (fr 1))
                       (box :id "side" (text "Sidebar"))
                       (box :id "main" (text "Main")))))
         (rendered (ebox-render tree))
         (side (car (ebox-selector-query tree "#side")))
         (main (car (ebox-selector-query tree "#main")))
         (side-w (plist-get (ebox-node-geometry side) :width))
         (main-w (plist-get (ebox-node-geometry main) :width)))
    (should (= side-w 7))
    (should (= main-w 33))
    (should (= (plist-get (ebox-node-geometry main) :x) 7))
    (should (string-match-p "SidebarMain" (substring-no-properties rendered)))))

;;;; H1: positioned paint clips overflow without trailing gap or drop

(ert-deftest ebox-pos-paint-clips-overflow-negative-and-overlapping-items ()
  "Positioned containers clip overflow, negative x, and overlaps cleanly."
  ;; 1. Clipped-out item past cw must not emit a trailing inter-item gap.
  (let* ((out (ebox-render
               '(box :width (px 12) :border ((px 1) solid "#888888")
                     (flex :width (px 10) :flex-direction row :column-gap (px 3)
                           (box :width (px 10) (text "AAAAAAAAAA"))
                           (box :width (px 5) (text "BBBBB")))))))
    (dolist (line (split-string out "\n"))
      (should (= (ebox-string-pixel-width line) 12))))
  ;; 2. Negative left offset (row-reverse overflow) clips left instead of dropping.
  (let* ((out (ebox-render
               '(flex :width (px 6) :flex-direction row-reverse
                      (box :width (px 10) :flex-shrink 0
                           (text "0123456789"))))))
    (should (equal (substring-no-properties out) "456789"))
    (should (= (ebox-string-pixel-width out) 6)))
  ;; 3. Overlapping grid items render at exact container width.
  (let* ((out (ebox-render
               '(grid :width (px 10)
                      :grid-template-columns ((px 10))
                      (box :grid-column 1 :grid-row 1 (text "1111111111"))
                      (box :grid-column 1 :grid-row 1 :width (px 4)
                           (text "XXXX"))))))
    (should (= (ebox-string-pixel-width out) 10))
    (should (string-prefix-p "XXXX" (substring-no-properties out)))))

;;;; H2: transparent image pads full width inside wider containers

(ert-deftest ebox-transparent-image-pads-full-width-in-box-and-row ()
  "Image node without background still pads full container width."
  (let* ((img (ebox-image-prepare "x" 4 1 :adapter 'placeholder))
         (boxed (ebox-render
                 (list 'box :width '(px 12) :border '((px 1) solid "#888888")
                       (list 'image :image img))))
         (row-out (ebox-render
                   (list 'row :width '(px 14)
                         (list 'box :width '(px 10) (list 'image :image img))
                         '(box :width (px 4) (text "TAIL"))))))
    (dolist (line (split-string boxed "\n"))
      (should (= (ebox-string-pixel-width line) 12)))
    (should (= (ebox-string-pixel-width row-out) 14))
    (should (string-suffix-p "TAIL" (substring-no-properties row-out)))))

;;;; H3: input shadow buffer zero leak & emulation-mode-map-alists cleanup

(ert-deftest ebox-input-shadow-buffers-reclaimed-on-text-change-detach-and-end ()
  "Input shadow buffers never leak on external change, detach, or hide."
  (let ((before (ebox-test--input-shadow-buffers)))
    (ebox-test-with-mounted
        (buffer root
                '(column :id "host"
                         (text :id "f1" "hello")
                         (text :id "f2" "world")
                         (box :id "f3wrap" (text :id "f3" "live")))
                :width 40)
      (switch-to-buffer buffer)
      (let ((host (car (ebox-selector-query root "#host")))
            (f1 (car (ebox-selector-query root "#f1")))
            (f2 (car (ebox-selector-query root "#f2")))
            (f3wrap (car (ebox-selector-query root "#f3wrap")))
            (f3 (car (ebox-selector-query root "#f3"))))
        ;; 1. Stale cached shadow is killed when external text changes before reopen.
        (let ((s1 (ebox-input-begin buffer f1 :keymap (make-sparse-keymap))))
          (should (local-variable-p 'emulation-mode-map-alists buffer))
          (ebox-input-end s1)
          (should-not (local-variable-p 'emulation-mode-map-alists buffer)))
        (should (= (length (ebox-test--input-shadow-buffers))
                   (1+ (length before))))
        (ebox-node-set-text f1 "changed")
        (let ((s2 (ebox-input-begin buffer f1)))
          (should (= (length (ebox-test--input-shadow-buffers))
                     (1+ (length before))))
          (ebox-input-end s2))
        ;; 2. Detaching node kills its cached shadow immediately.
        (ebox-node-remove f1)
        (should (= (length (ebox-test--input-shadow-buffers)) (length before)))
        ;; 3. Replace-children kills cached shadow in removed subtree.
        (let ((s3 (ebox-input-begin buffer f2)))
          (ebox-input-end s3))
        (should (= (length (ebox-test--input-shadow-buffers))
                   (1+ (length before))))
        (ebox-node-replace-children host (list f3wrap))
        (should (= (length (ebox-test--input-shadow-buffers)) (length before)))
        ;; 4. Active session whose target hides releases cleanly on flush.
        (let ((s4 (ebox-input-begin buffer f3 :keymap (make-sparse-keymap))))
          (should (eq (ebox-input-active-p buffer) s4))
          (ebox-node-put f3wrap :visibility 'hidden)
          (should-not (ebox-input-active-p buffer))
          (should-not (local-variable-p 'emulation-mode-map-alists buffer)))))
    (should (= (length (ebox-test--input-shadow-buffers)) (length before)))))

;;;; H4: structural, sibling, and :has selector invalidation on live mutations

(ert-deftest ebox-structural-and-sibling-selectors-repaint-on-mutations ()
  "Mutations repaint :first-child, :last-child, +, ~, and :has targets."
  (let ((rules '((".item:first-child" :color "#ff0000")
                 (".item:last-child" :color "#00ff00")
                 (".lead.on + .next" :color "#0000ff")
                 (".card:has(.flag.active-flag)" :background-color "#222244"))))
    (ebox-test-with-mounted
        (buffer root
                (list 'column :ecss rules
                      '(column :id "list"
                               (box :id "i1" :class "item" (text "ONE"))
                               (box :id "i2" :class "item" (text "TWO"))
                               (box :id "i3" :class "item" (text "THREE")))
                      '(column :id "sibs"
                               (box :id "lead" :class "lead" (text "LEAD"))
                               (box :id "next" :class "next" (text "NEXT")))
                      '(box :id "card" :class "card"
                            (box :id "flag" :class "flag" (text "FLAG"))))
                :width 20)
      (let ((i1 (car (ebox-selector-query root "#i1")))
            (i3 (car (ebox-selector-query root "#i3")))
            (lead (car (ebox-selector-query root "#lead")))
            (flag (car (ebox-selector-query root "#flag"))))
        ;; Remove first child -> TWO becomes :first-child (#ff0000).
        (ebox-node-remove i1)
        (should (equal (plist-get (ebox-test-first-face
                                   (buffer-substring (ebox-test--text-pos-in-buffer "TWO")
                                                     (+ 3 (ebox-test--text-pos-in-buffer "TWO"))))
                                  :foreground)
                       "#ff0000"))
        ;; Remove last child -> TWO also becomes :last-child (#00ff00 wins later).
        (ebox-node-remove i3)
        (should (equal (plist-get (ebox-test-first-face
                                   (buffer-substring (ebox-test--text-pos-in-buffer "TWO")
                                                     (+ 3 (ebox-test--text-pos-in-buffer "TWO"))))
                                  :foreground)
                       "#00ff00"))
        ;; Class change on .lead invalidates adjacent sibling .next.
        (ebox-node-put lead :class "lead on")
        (should (equal (plist-get (ebox-test-first-face
                                   (buffer-substring (ebox-test--text-pos-in-buffer "NEXT")
                                                     (+ 4 (ebox-test--text-pos-in-buffer "NEXT"))))
                                  :foreground)
                       "#0000ff"))
        ;; Descendant class change invalidates ancestor :has(...).
        (ebox-node-put flag :class "flag active-flag")
        (should (equal (ebox-test--face-attr-anywhere
                        (buffer-substring (ebox-test--text-pos-in-buffer "FLAG")
                                          (+ 4 (ebox-test--text-pos-in-buffer "FLAG")))
                        :background)
                       "#222244"))))))

;;;; H5: row strut does not claim column-0 ebox-offset

(ert-deftest ebox-row-strut-never-steals-column-zero-offset ()
  "Leading row strut carries no ebox-offset; column-0 caret lands on char 0."
  (ebox-test-with-mounted (buffer root '(column (text :id "field" "abc")) :width 20)
    (switch-to-buffer buffer)
    (let* ((field (car (ebox-selector-query root "#field")))
           (session (ebox-input-begin buffer field :caret 0)))
      (unwind-protect
          (progn
            (should (eq (char-after (point)) ?a))
            (when (eq (char-after (point-min)) ?\u200b)
              (should-not (get-text-property (point-min) 'ebox-offset)))
            (execute-kbd-macro (kbd "C-SPC C-f"))
            (let ((ovs (cl-remove-if-not
                        (lambda (ov) (eq (overlay-get ov 'face) 'region))
                        (overlays-in (point-min) (point-max)))))
              (should (= (length ovs) 1))
              (should (equal (buffer-substring-no-properties
                              (overlay-start (car ovs)) (overlay-end (car ovs)))
                             "a"))))
        (ebox-input-end session)))))

;;;; H6: IME preedit underline clears when committed text equals preedit

(ert-deftest ebox-ime-preedit-underline-clears-when-committed-text-matches ()
  "Committing text identical to preedit clears the preedit underline."
  (ebox-test-with-mounted
      (buffer root '(column (box :width (ch 10) (text :id "field" "ab"))) :width 40)
    (switch-to-buffer buffer)
    (let* ((field (car (ebox-selector-query root "#field")))
           (session (ebox-input-begin buffer field)))
      (unwind-protect
          (progn
            (let ((ns-working-text "c"))
              (call-interactively (lookup-key special-event-map [ns-put-working-text])))
            (let ((pos (ebox-test--text-pos-in-buffer "c")))
              (should (ebox-test--face-attr-anywhere
                       (buffer-substring pos (1+ pos)) :underline)))
            ;; Committing "c" leaves displayed text "abc" unchanged, yet preedit ends.
            (execute-kbd-macro "c")
            (should (equal (ebox-input-text session) "abc"))
            (let ((pos (ebox-test--text-pos-in-buffer "c")))
              (should-not (ebox-test--face-attr-anywhere
                           (buffer-substring pos (1+ pos)) :underline))))
        (ebox-input-end session)))))

;;;; H7: GUI/TTY border rules switch cleanly without poisoning cache

(ert-deftest ebox-border-rules-switch-cleanly-between-gui-and-tty ()
  "Alternating GUI and TTY renders switches box-drawing rules cleanly."
  (let ((form '(box :width (px 10) :border ((px 1) solid "#4488cc") (text "Hi")))
        tty-first gui-mid tty-second)
    (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) nil))
              ((symbol-function 'display-graphic-p) (lambda (&optional _f) nil)))
      (setq tty-first (ebox-test-render-text form)))
    (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) 'ns))
              ((symbol-function 'display-graphic-p) (lambda (&optional _f) t)))
      (setq gui-mid (ebox-test-render-text form)))
    (cl-letf (((symbol-function 'window-system) (lambda (&optional _f) nil))
              ((symbol-function 'display-graphic-p) (lambda (&optional _f) nil)))
      (setq tty-second (ebox-test-render-text form)))
    (should (string-match-p "│" tty-first))
    (should-not (string-match-p "│" gui-mid))
    (should (string-match-p "│" tty-second))))

;;;; H8/H9: image tag accepts styles and malformed SVG does not crash

(ert-deftest ebox-image-tag-accepts-styles-and-malformed-svg-is-safe ()
  "Image nodes accept style declarations and malformed SVGs prepare safely."
  (let* ((img (ebox-image-prepare "pic" 3 1 :adapter 'placeholder))
         (created (ebox-node-create 'image
                                    (list :image img
                                          :background-color "#112233"
                                          :width '(px 6))))
         (built (ebox-build (list 'image :image img
                                  :background-color "#223344"
                                  :width '(px 6)))))
    (should (equal (ebox-test--face-attr-anywhere (ebox-render created) :background)
                   "#112233"))
    (should (equal (ebox-test--face-attr-anywhere (ebox-render built) :background)
                   "#223344"))
    ;; Malformed SVG bytes must not error during preparation.
    (let ((bad (ebox-image-prepare '(image :type svg :data "<svg><unclosed") 4 2)))
      (should (plist-get (ebox-image-info bad) :adapter)))))

;;;; H11: hidden combining cluster keeps exact width under slicing

(ert-deftest ebox-hidden-combining-cluster-keeps-exact-width-on-splice ()
  "Hidden multi-codepoint clusters splice with exact pixel width."
  (let* ((text (concat "a" (string #x0301) "bc"))
         (visible (ebox-render
                   `(box :width (px 10) :border ((px 1) solid "#888888")
                         (box (text ,text)))))
         (hidden (ebox-render
                  `(box :width (px 10) :border ((px 1) solid "#888888")
                        (box :visibility hidden (text ,text))
                        (box :position absolute :left (px 1) :top (lh 0)
                             :width (px 2) (text "OV"))))))
    (should (= (length (split-string visible "\n"))
               (length (split-string hidden "\n"))))
    (dolist (line (split-string hidden "\n"))
      (should (= (ebox-string-pixel-width line) 10)))))

;;;; H12: column wrap flex sizes columns to content & >64 items resolve

(ert-deftest ebox-flex-column-wrap-sizes-columns-to-content-and-handles-many-items ()
  "Wrapping column flex places columns side by side and resolves >64 items."
  ;; Default align-content (stretch) splits container across wrapped columns.
  (let* ((tree (ebox-build
                '(flex :flex-direction column :flex-wrap wrap
                       :width (px 20) :height (lh 2)
                       (box :id "a" (text "AA"))
                       (box :id "b" (text "BB"))
                       (box :id "c" (text "CC")))))
         (_ (ebox-render tree))
         (ca (car (ebox-selector-query tree "#a")))
         (cc (car (ebox-selector-query tree "#c"))))
    (should (= (plist-get (ebox-node-geometry ca) :x) 0))
    (should (< (plist-get (ebox-node-geometry cc) :x) 20))
    (should (= (plist-get (ebox-node-geometry cc) :y) 0)))
  ;; With align-content flex-start, wrapped columns pack to their intrinsic width.
  (let* ((tree (ebox-build
                '(flex :flex-direction column :flex-wrap wrap
                       :align-content flex-start
                       :width (px 20) :height (lh 2)
                       (box :id "a" (text "AA"))
                       (box :id "b" (text "BB"))
                       (box :id "c" (text "CC")))))
         (rendered (ebox-test-render-text tree))
         (cc (car (ebox-selector-query tree "#c"))))
    (should (= (plist-get (ebox-node-geometry cc) :x) 2))
    (should (= (plist-get (ebox-node-geometry cc) :y) 0))
    (should (string-match-p "AACC" rendered)))
  ;; More than 64 clamped flex items must finish resolving cleanly.
  (let* ((items (mapcar (lambda (i)
                          `(box :flex-grow 1 :max-width (px 1)
                                (text ,(if (= (mod i 2) 0) "a" "b"))))
                        (number-sequence 1 70)))
         (row-tree (ebox-build `(flex :flex-direction row :width (px 70) ,@items)))
         (out (ebox-render row-tree)))
    (should (= (ebox-string-pixel-width out) 70))))

;;;; H13: unmount cleans up pointer hover callbacks and transient hover text

(ert-deftest ebox-unmount-clears-hover-callbacks-and-transient-state ()
  "Unmounting invokes hover leave callback and clears transient hover state."
  (let ((events nil)
        (tree nil))
    (setq tree
          (ebox-build
           `(box :id "btn"
                 :hover ,(lambda (entered) (push entered events))
                 :hover-content "HOVERED"
                 (text "IDLE"))))
    (let ((buf1 (generate-new-buffer " *ebox-unmount-hover-1*"))
          (buf2 (generate-new-buffer " *ebox-unmount-hover-2*")))
      (unwind-protect
          (let ((btn (car (ebox-selector-query tree "#btn"))))
            (ebox-mount buf1 tree :width 20)
            (ebox-pointer-set-hover buf1 btn)
            (should (equal events '(t)))
            (should (string-match-p "HOVERED" (ebox-test-buffer-text buf1)))
            (ebox-unmount-buffer buf1)
            (should (equal events '(nil t)))
            ;; Remounting the same tree must show IDLE, not stale HOVERED.
            (ebox-mount buf2 tree :width 20)
            (should (string-match-p "IDLE" (ebox-test-buffer-text buf2)))
            (should-not (string-match-p "HOVERED" (ebox-test-buffer-text buf2))))
        (when (buffer-live-p buf1) (kill-buffer buf1))
        (when (buffer-live-p buf2) (kill-buffer buf2))))))

;;;; M1: interactive scroll commands use ebox-scroll-step & inline scroll-into-view

(ert-deftest ebox-scroll-commands-use-step-and-scroll-inline-text-into-view ()
  "Interactive scroll honors ebox-scroll-step; scroll-into-view handles inline text."
  (let ((rows (mapcar (lambda (i) `(box (text :id ,(format "t%d" i)
                                              ,(format "Row %d" i))))
                      (number-sequence 1 12))))
    (ebox-test-with-mounted
        (buffer root
                `(box :id "sc" :width (px 12) :height (lh 3) :overflow scroll
                      (column ,@rows))
                :width 20 :height 6)
      (switch-to-buffer buffer)
      (goto-char (point-min))
      (let ((sc (car (ebox-selector-query root "#sc")))
            (ebox-scroll-step 3)
            (current-prefix-arg nil))
        (call-interactively #'ebox-scroll-down)
        (should (= (ebox-node-scroll-offset sc) 3))
        (let ((current-prefix-arg 2))
          (call-interactively #'ebox-scroll-down))
        (should (= (ebox-node-scroll-offset sc) 5))
        (call-interactively #'ebox-scroll-up)
        (should (= (ebox-node-scroll-offset sc) 2))
        ;; Inline text node inside a box scrolls into view properly.
        (let ((t10 (car (ebox-selector-query root "#t10"))))
          (ebox-node-scroll-into-view t10)
          (should (>= (ebox-node-scroll-offset sc) 7))
          (should (string-match-p "Row 10" (ebox-test-buffer-text buffer))))))))

;;;; M2: :hover-style (:text-decoration-line none) overrides base underline

(ert-deftest ebox-hover-style-text-decoration-none-overrides-underline ()
  "Hover style `:text-decoration-line none' clears inherited underline."
  (let* ((out (ebox-render
               '(box :text-decoration-line underline
                     :hover-style (:text-decoration-line none)
                     (text "Link"))))
         (mface (get-text-property 0 'mouse-face out)))
    (should (ebox-test--face-attr-anywhere out :underline))
    (should mface)
    (should (plist-member mface :underline))
    (should-not (plist-get mface :underline))))

;;;; M3: stale focus clearing & scrolled-out check with margin-top

(ert-deftest ebox-focus-clears-stale-disabled-state-and-margin-scroll-check ()
  "Stale disabled focus clears `:focus' style; margin-top scroll check stays exact."
  (let ((rules '((".btn:focus" :color "#ff3300"))))
    (ebox-test-with-mounted
        (buffer root
                `(column :ecss ,rules
                         (box :id "b1" :class "btn" :tab-index 0 (text "B1"))
                         (box :id "sc" :margin-top (lh 4) :height (lh 2)
                              :overflow scroll
                              (column
                               (box :id "s1" :tab-index 0 (text "S1"))
                               (box :id "s2" :tab-index 0 (text "S2"))
                               (box :id "s3" :tab-index 0 (text "S3"))))
                         (box :position absolute :left (px 0) :top (lh 5)
                              :width (px 20) :height (lh 2) (text "COVER")))
                :width 20 :height 12)
      (let ((b1 (car (ebox-selector-query root "#b1")))
            (s1 (car (ebox-selector-query root "#s1")))
            (s3 (car (ebox-selector-query root "#s3"))))
        (ebox-focus b1 buffer)
        (should (eq (ebox-focused-node buffer) b1))
        (should (equal (ebox-test--face-attr-anywhere
                        (buffer-substring (ebox-test--text-pos-in-buffer "B1")
                                          (+ 2 (ebox-test--text-pos-in-buffer "B1")))
                        :foreground)
                       "#ff3300"))
        (ebox-node-put b1 :disabled t)
        (should-not (ebox-focused-node buffer))
        (should-not (equal (ebox-test--face-attr-anywhere
                            (buffer-substring (ebox-test--text-pos-in-buffer "B1")
                                              (+ 2 (ebox-test--text-pos-in-buffer "B1")))
                            :foreground)
                           "#ff3300"))
        ;; Visible s1 (lines 5..6) is covered by overlay and NOT scrolled out;
        ;; truly scrolled-out s3 (line 7) stays a reachable tab stop.
        (let ((stops (ebox-focus-stops buffer)))
          (should-not (memq s1 stops))
          (should (memq s3 stops)))))))

;;;; M5: content-box min/max dimensions, clamped definite height, and row % width

(ert-deftest ebox-box-sizing-content-box-and-row-percentage-widths ()
  "Content-box min/max includes padding; definite height clamps; row % uses cw."
  (let* ((tree (ebox-build
                '(column :width (px 40)
                         (row :width (px 40)
                              (box :id "cb"
                                   :box-sizing content-box
                                   :padding-inline (px 2) :padding-block (lh 1)
                                   :min-width (px 10) :min-height (lh 2)
                                   (text "x")))
                         (box :id "clamped" :height (lh 10) :max-height (lh 4)
                              (box :id "half" :height (% 50) (text "H")))
                         (row :id "pctrow" :width (px 20)
                              (box :id "p1" :width (% 50) (text "A"))
                              (box :id "p2" :width (% 50) (text "B")))))))
    (ebox-render tree)
    (let ((cb (car (ebox-selector-query tree "#cb")))
          (half (car (ebox-selector-query tree "#half")))
          (p1 (car (ebox-selector-query tree "#p1")))
          (p2 (car (ebox-selector-query tree "#p2"))))
      (should (= (plist-get (ebox-node-geometry cb) :width) 14))
      (should (= (plist-get (ebox-node-geometry cb) :height) 4))
      (should (= (plist-get (ebox-node-geometry half) :height) 2))
      (should (= (plist-get (ebox-node-geometry p1) :width) 10))
      (should (= (plist-get (ebox-node-geometry p2) :width) 10)))))

;;;; M8: :natural-height metric, compile-time :opacity check, overlay order

(ert-deftest ebox-metrics-natural-height-opacity-validation-and-overlay-order ()
  "Box metrics expose :natural-height; :opacity validates; top overlay occludes."
  ;; 1. Compile-time validation rejects out-of-range :opacity.
  (should-error (ebox-style-compile-declarations '(:opacity 1.5)) :type 'error)
  (should-error (ebox-style-compile-declarations '(:opacity -0.1)) :type 'error)
  (should (ebox-style-compile-declarations '(:opacity 0.5)))
  ;; 2. Box metrics key is :natural-height and top overlay occludes earlier one.
  (ebox-test-with-mounted
      (buffer root
              '(box :id "host" :width (px 12) :height (lh 3)
                    (text "BASE")
                    (box :id "ov1" :position absolute :left (px 0) :top (lh 0)
                         :width (px 8) :height (lh 1) (text "FIRST"))
                    (box :id "ov2" :position absolute :left (px 0) :top (lh 0)
                         :width (px 8) :height (lh 1) (text "SECOND")))
              :width 12 :height 3)
    (let* ((host (car (ebox-selector-query root "#host")))
           (ov1 (car (ebox-selector-query root "#ov1")))
           (ov2 (car (ebox-selector-query root "#ov2")))
           (metrics (ebox-node-box-metrics host)))
      (should (plist-member metrics :natural-height))
      (should-not (plist-member metrics :natural-width))
      ;; Later overlay ov2 covers ov1 at the same coordinates, so ov1 has no bounds.
      (should (ebox-node-bounds ov2))
      (should-not (ebox-node-bounds ov1)))))

(provide 'ebox-regression-tests)

;;; ebox-regression-tests.el ends here
