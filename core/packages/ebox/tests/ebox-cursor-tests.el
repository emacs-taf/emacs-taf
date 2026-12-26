;;; ebox-cursor-tests.el --- Multi-column cursor, scroll anchor, and region tests -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Public-API tests for column-confined cursor motion, scroll cursor anchoring
;; across multi-column `:overflow scroll' containers, wide-spacer cursor
;; shaping, column-clipped region overlays, and multi-screen `kill-ring-save'.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'ebox)
(require 'ebox-test-support)

(defun ebox-cursor-test--three-column-form ()
  "Return a 3-column Ebox DSL tree modeling Left TOC | Center Article | Right Outline."
  `(row :width (ch 72) :height (lh 6)
        (column :id "nav" :width (ch 16) :height (lh 6) :overflow scroll
                ,@(cl-loop for i from 1 to 14
                           collect (if (zerop (% i 2))
                                       `(box (text ,(format "章节 %02d 指南" i)))
                                     `(box :keymap ,(ebox-keymap-create :activate #'ignore)
                                           (text ,(format "Nav-%02d" i))))))
        (column :id "art" :width (ch 40) :height (lh 6) :overflow scroll
                :cross-align center
                (column :width (ch 32)
                        (box (text "Alpha beta gamma delta"))
                        (box (text "Short heading"))
                        (box :height (lh 1))
                        (box (text "Epsilon zeta eta theta"))
                        (box (text "  (let ((x 1))"))
                        (box (text "    (+ x 2))"))
                        ,@(cl-loop for i from 1 to 12
                                   collect `(box (text ,(format "Body paragraph line %02d end" i))))))
        (column :id "out" :width (ch 16) :height (lh 6) :overflow scroll
                ,@(cl-loop for i from 1 to 10
                           collect `(box (text ,(format "Outline %02d" i)))))))

(ert-deftest ebox-text-selectable-distinguishes-prose-controls-and-margins ()
  "Selectable-text predicate accepts authored prose and rejects controls/spacers."
  (ebox-test-with-mounted (buffer root (ebox-cursor-test--three-column-form))
    (with-current-buffer buffer
      (let* ((art (car (ebox-selector-query root "#art")))
             (nav (car (ebox-selector-query root "#nav")))
             (prose-pos (ebox-cursor-first-text-position art buffer))
             (btn-pos (ebox-node-position (car (ebox-node-children nav)))))
        (should (integerp prose-pos))
        (should (ebox-text-selectable-at-p prose-pos buffer))
        (should (eq (ebox-cursor-pane-at prose-pos buffer) art))
        ;; Interactive button returns nil unless ALLOW-INTERACTIVE is non-nil.
        (should-not (ebox-text-selectable-at-p btn-pos buffer))
        (should (ebox-text-selectable-at-p btn-pos buffer t))
        ;; Centering margin cell to the left of prose is non-text padding.
        (should-not (ebox-text-selectable-at-p (1- prose-pos) buffer))
        ;; Empty spacer row (row 2 inside `art', char 8 after 7-char Nav slice) is non-text.
        (save-excursion
          (goto-char (point-min))
          (forward-line 2)
          (forward-char 8)
          (should (eq (ebox-cursor-pane-at (point) buffer) art))
          (should-not (ebox-text-selectable-at-p (point) buffer)))))))

(ert-deftest ebox-cursor-motion-stays-confined-inside-active-column ()
  "Character, word, line and bol/eol motion never crosses into sidebars."
  (let ((buffer (generate-new-buffer " *ebox-cursor-motion*"))
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (set-buffer buffer)
          (let* ((root (ebox-mount buffer (ebox-cursor-test--three-column-form)
                                   :width 576 :height 6))
                 (art (car (ebox-selector-query root "#art")))
                 (start (ebox-cursor-first-text-position art buffer)))
            (setq-local ebox-cursor-locked-pane art)
            (goto-char start)
            (should (looking-at "Alpha beta gamma delta"))
            ;; C-e stops right after "delta", never entering Right Outline.
            (ebox-cursor-end-of-line)
            (should (eq (char-before) ?a))
            (should-not (looking-at "Outline"))
            ;; Forward char at end of Center row wraps to row 2 of Center ("Short heading").
            (ebox-cursor-forward-char 1)
            (should (looking-at "Short heading"))
            ;; Backward char wraps back to end of row 1 of Center.
            (ebox-cursor-backward-char 1)
            (should (eq (char-before) ?a))
            ;; Step to offset 14 ("gamma") on row 0, then step down across short row + empty row!
            (goto-char (+ start 11))
            (should (looking-at "gamma delta"))
            (let ((this-command 'ebox-cursor-next-line)
                  (last-command nil))
              (ebox-cursor-next-line 1)
              ;; Row 1 ("Short heading" length 13): clamped inside Center, never in Right Outline!
              (should (eq (ebox-cursor-pane-at (point) buffer) art))
              (should-not (looking-at "Outline"))
              (setq last-command 'ebox-cursor-next-line)
              ;; Row 2 (empty spacer row): stays inside Center, never in Right Outline!
              (ebox-cursor-next-line 1)
              (should (eq (ebox-cursor-pane-at (point) buffer) art))
              (should-not (looking-at "Outline"))
              (setq last-command 'ebox-cursor-next-line)
              ;; Row 3 ("Epsilon zeta eta theta"): restores goal column to char 11 ("a eta theta")!
              (ebox-cursor-next-line 1)
              (should (looking-at "a eta theta")))
            ;; Word motion wraps inside Center without touching Nav or Outline words.
            (goto-char start)
            (ebox-cursor-forward-word 5)
            (should (eq (ebox-cursor-pane-at (point) buffer) art))
            ;; Stepping past bottom edge auto-scrolls only Center Article.
            (ebox-cursor-next-line 10)
            (should (> (ebox-node-scroll-offset art) 0))
            (should (= (ebox-node-scroll-offset (car (ebox-selector-query root "#nav"))) 0))
            (should (= (ebox-node-scroll-offset (car (ebox-selector-query root "#out"))) 0))))
      (set-window-configuration config)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest ebox-scroll-keeps-cursor-pinned-on-neighbor-and-own-scrolls ()
  "Scrolling neighbor columns causes zero drift; scrolling own column follows and clamps."
  (let ((buffer (generate-new-buffer " *ebox-cursor-scroll*"))
        (config (current-window-configuration)))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (set-buffer buffer)
          (let* ((root (ebox-mount buffer (ebox-cursor-test--three-column-form)
                                   :width 576 :height 6))
                 (nav (car (ebox-selector-query root "#nav")))
                 (art (car (ebox-selector-query root "#art")))
                 (out (car (ebox-selector-query root "#out")))
                 (start (ebox-cursor-first-text-position art buffer)))
            (setq-local ebox-cursor-locked-pane art)
            ;; Place cursor on "Epsilon" on row 3 of Center Article.
            (goto-char start)
            (ebox-cursor-next-line 3)
            (ebox-cursor-forward-char 8)
            (should (looking-at "zeta eta theta"))
            ;; 1. Scroll Left Nav (which alternates ASCII and CJK char counts!) and Right Outline:
            ;;    point in Center Article must stay on the exact word "zeta"!
            (ebox-node-set-scroll nav 1)
            (should (looking-at "zeta eta theta"))
            (ebox-node-set-scroll nav 3)
            (should (looking-at "zeta eta theta"))
            (ebox-node-set-scroll out 2)
            (should (looking-at "zeta eta theta"))
            ;; 2. Scroll Center Article down by 2 rows: row 3 moves to row 1, cursor rides with "zeta"!
            (ebox-node-set-scroll art 2)
            (should (= (line-number-at-pos (point)) 2))
            (should (looking-at "zeta eta theta"))
            ;; 3. Scroll Center Article down past "zeta": cursor clamps at top of Center Article
            ;;    at preserved horizontal offset (never jumping to Nav or Outline!).
            (let ((last-command 'ebox-scroll-down))
              (ebox-node-set-scroll art 8)
              (should (= (line-number-at-pos (point)) 1))
              (should (eq (ebox-cursor-pane-at (point) buffer) art))
              (should (looking-at "agraph line 03 end")))))
      (set-window-configuration config)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest ebox-wide-spacer-narrows-box-cursor-without-hiding ()
  "A `box' cursor narrows to `(bar . 2)' on wide layout spacers and restores on text."
  (ebox-test-with-mounted (buffer root (ebox-cursor-test--three-column-form))
    (with-current-buffer buffer
      (let* ((art (car (ebox-selector-query root "#art")))
             (start (ebox-cursor-first-text-position art buffer)))
        (setq-local cursor-type 'box
                    ebox-cursor-locked-pane art)
        (goto-char start)
        (run-hooks 'post-command-hook)
        (should (eq cursor-type 'box))
        ;; Move to end of "Short heading" (which sits on a wide trailing fill space).
        (ebox-cursor-next-line 1)
        (ebox-cursor-end-of-line)
        (run-hooks 'post-command-hook)
        (should (equal cursor-type '(bar . 2)))
        ;; Move back onto authored text: restores `box'.
        (ebox-cursor-beginning-of-line)
        (run-hooks 'post-command-hook)
        (should (eq cursor-type 'box))))))

(ert-deftest ebox-multi-screen-column-selection-and-kill-ring-save ()
  "Region overlays and `kill-ring-save' isolate active column across scrolled screens."
  (let ((buffer (generate-new-buffer " *ebox-cursor-region*"))
        (config (current-window-configuration))
        (transient-mark-mode t))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (set-buffer buffer)
          (let* ((root (ebox-mount buffer (ebox-cursor-test--three-column-form)
                                   :width 576 :height 6))
                 (art (car (ebox-selector-query root "#art")))
                 (start (ebox-cursor-first-text-position art buffer)))
            (setq-local ebox-allow-text-selection t
                        ebox-cursor-locked-pane art)
            (goto-char start)
            (execute-kbd-macro (kbd "C-SPC"))
            ;; Scroll down 6 rows (so row 0 mark is completely off-screen!) and move to line end.
            (ebox-cursor-next-line 8)
            (ebox-cursor-end-of-line)
            (should (region-active-p))
            ;; Redisplay region highlight overlays stay strictly inside Center Article!
            (let ((rol (funcall redisplay-highlight-region-function
                                (region-beginning) (region-end) (selected-window) nil)))
              (unwind-protect
                  (progn
                    (should (eq (car rol) 'ebox-region))
                    (should (> (length (cdr rol)) 0))
                    (dolist (ov (cdr rol))
                      (let ((txt (buffer-substring-no-properties
                                  (overlay-start ov) (overlay-end ov))))
                        (should-not (string-match-p "Nav-\\|章节\\|Outline" txt)))))
                (funcall redisplay-unhighlight-region-function rol)))
            ;; Native `kill-ring-save' extracts off-screen + visible Center lines cleanly
            ;; with zero sidebar text and preserved code block indentation!
            (call-interactively #'kill-ring-save)
            (let ((copied (car kill-ring)))
              (should (string-prefix-p "Alpha beta gamma delta\nShort heading\n\nEpsilon zeta eta theta\n  (let ((x 1))\n    (+ x 2))\nBody paragraph line 01 end"
                                       copied))
              (should-not (string-match-p "Nav-\\|章节\\|Outline" copied)))))
      (set-window-configuration config)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest ebox-cursor-panes-and-exchange-offscreen-mark ()
  "`ebox-cursor-panes' lists columns left-to-right and `ebox-cursor-exchange-point-and-mark' reveals off-screen marks."
  (let ((buffer (generate-new-buffer " *ebox-cursor-exchange*"))
        (config (current-window-configuration))
        (transient-mark-mode t))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (set-buffer buffer)
          (let* ((root (ebox-mount buffer (ebox-cursor-test--three-column-form)
                                   :width 576 :height 6))
                 (nav (car (ebox-selector-query root "#nav")))
                 (art (car (ebox-selector-query root "#art")))
                 (out (car (ebox-selector-query root "#out"))))
            (should (equal (ebox-cursor-panes buffer) (list nav art out)))
            (setq-local ebox-allow-text-selection t
                        ebox-cursor-locked-pane art)
            (goto-char (ebox-cursor-first-text-position art buffer))
            (ebox-cursor-forward-char 6)
            (should (looking-at "beta gamma delta"))
            (execute-kbd-macro (kbd "C-SPC"))
            (ebox-cursor-next-line 10)
            (should (> (ebox-node-scroll-offset art) 0))
            (should (looking-at "aragraph line 05 end"))
            ;; Exchange point and off-screen mark: scrolls back to top and lands on "beta"!
            (ebox-cursor-exchange-point-and-mark)
            (should (= (ebox-node-scroll-offset art) 0))
            (should (looking-at "beta gamma delta"))
            (should (region-active-p))))
      (set-window-configuration config)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest ebox-selection-highlight-uses-native-region-and-syncs-polarity ()
  "Selection overlays use native `region' face and sync polarity when canvas flips light/dark."
  (let ((buffer (generate-new-buffer " *ebox-selection-polarity*"))
        (config (current-window-configuration))
        (transient-mark-mode t))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (set-buffer buffer)
          (let ((root (ebox-mount
                       buffer
                       '(column :background-color "#FFFFFF" :color "#1F2328"
                                "Native Emacs region highlight"))))
            (setq-local ebox-allow-text-selection t)
            (ebox-cursor-mark-pane)
            (let ((rol (funcall redisplay-highlight-region-function
                                (region-beginning) (region-end) (selected-window) nil)))
              (unwind-protect
                  (let ((light-remap (copy-tree (cdr (assq 'region face-remapping-alist)))))
                    (should (eq (car rol) 'ebox-region))
                    (should (eq (overlay-get (cadr rol) 'face) 'region))
                    (ebox-node-put root :background-color "#141517")
                    (let ((dark-remap (cdr (assq 'region face-remapping-alist))))
                      ;; Same-polarity canvas keeps native `region' (nil remap);
                      ;; opposite-polarity canvas remaps `region' automatically.
                      (should (not (equal (null light-remap) (null dark-remap))))))
                (funcall redisplay-unhighlight-region-function rol)))))
      (set-window-configuration config)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest ebox-abs-and-flex-multi-pane-box-selection-and-padded-lyrics ()
  "Positioned `:position absolute' and `flex' panes confine selection to their box and trim padded spaces."
  (let ((buffer (generate-new-buffer " *ebox-abs-flex-panes*"))
        (config (current-window-configuration))
        (transient-mark-mode t))
    (unwind-protect
        (progn
          (set-window-buffer (selected-window) buffer)
          (set-buffer buffer)
          (let* ((root
                  (ebox-mount
                   buffer
                   '(flex :flex-direction column :width (ch 72) :height (lh 8)
                          (box :position relative :width (ch 72) :height (lh 6)
                               (flex :id "side" :position absolute :left (ch 0) :top (lh 0)
                                     :width (ch 14) :height (lh 6) :flex-direction column
                                     (box (text "每日推荐"))
                                     (box (text "排行榜"))
                                     (box (text "最近播放"))
                                     (box (text "我的歌单")))
                               (flex :id "songs" :position absolute :left (ch 14) :top (lh 0)
                                     :width (ch 34) :height (lh 6) :flex-direction column
                                     (box (text "14 别问深秋   伍珂玥"))
                                     (box (text "15 爱呀       金玟岐"))
                                     (box (text "16 imu        龚子婕"))
                                     (box (text "17 寻人启事   徐佳莹")))
                               (flex :id "lyrics" :position absolute :left (ch 48) :top (lh 0)
                                     :width (ch 24) :height (lh 6) :flex-direction column
                                     (box (text "    孤单绕着思念    "))
                                     (box (text "    每一步每一晚    "))
                                     (box (text "                    "))
                                     (box (text "    你会翻过山      "))
                                     (box (text "    看到万丈晴天    "))))
                          (box :id "bar" :width (ch 72) :height (lh 2)
                               (text "亲爱的你啊 - 任素汐")))
                   :width 72 :height 8))
                 (side (car (ebox-selector-query root "#side")))
                 (songs (car (ebox-selector-query root "#songs")))
                 (lyrics (car (ebox-selector-query root "#lyrics")))
                 (bar (car (ebox-selector-query root "#bar"))))
            (should (equal (ebox-cursor-panes buffer) (list side bar songs lyrics)))
            ;; Trailing/leading centering spaces on padded lyrics are non-text!
            (let ((lyric-start (ebox-cursor-first-text-position lyrics buffer)))
              (should (eq (ebox-cursor-pane-at lyric-start buffer) lyrics))
              (should (ebox-text-selectable-at-p lyric-start buffer))
              (should-not (ebox-text-selectable-at-p (1- lyric-start) buffer))
              ;; Select across all lyrics including the all-space stanza gap row:
              ;; overlays never touch Left Sidebar or Center Songs and skip blank gap!
              (setq-local ebox-allow-text-selection t
                          ebox-cursor-locked-pane lyrics)
              (ebox-cursor-mark-pane)
              (let ((rol (funcall redisplay-highlight-region-function
                                  (region-beginning) (region-end) (selected-window) nil)))
                (unwind-protect
                    (progn
                      (should (eq (car rol) 'ebox-region))
                      (should (= (length (cdr rol)) 4))
                      (dolist (ov (cdr rol))
                        (let ((txt (buffer-substring-no-properties
                                    (overlay-start ov) (overlay-end ov))))
                          (should-not (string-match-p "排行榜\\|别问深秋\\|爱呀\\|^ +\\| +$" txt)))))
                  (funcall redisplay-unhighlight-region-function rol)))
              (call-interactively #'kill-ring-save)
              (should (equal (car kill-ring)
                             "孤单绕着思念\n每一步每一晚\n\n你会翻过山\n看到万丈晴天")))))
      (set-window-configuration config)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(provide 'ebox-cursor-tests)

;;; ebox-cursor-tests.el ends here
