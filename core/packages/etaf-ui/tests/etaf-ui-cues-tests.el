;;; etaf-ui-cues-tests.el --- Tests for dynamic key-cue components and slots -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'ebox)

(etaf-define-component etaf-ui-cues-test--themed (&key theme body-fn)
  "Provide THEME to BODY-FN inside cue tests."
  :setup
  (etaf-theme-provide theme)
  :render
  (funcall body-fn))

(ert-deftest etaf-ui-cues-region-badge-gutter-and-invariant-width ()
  "In `contextual' mode, region badges, 2ch number gutters and button cue slots keep invariant width."
  (let ((etaf-key-cue-mode 'contextual)
        (buf (generate-new-buffer " *etaf-ui-cues-test*"))
        (pressed nil)
        (theme (etaf-ui-theme-tokens '(:bg "#191a1c" :fg "#E9ECF1" :accent "#EC4141"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-ui-cues-test--themed
              :theme theme
              :body-fn
              (lambda ()
                (etaf-view
                  (column
                    (etaf-panel :title "导航" :region-id 'nav :region-key "g"
                      (column :region '(:id nav :label "导航" :key "g" :direct t :number-mode activate)
                        (row :ref 'nav-1 :tab-index 0 :number-item t
                             :on-press (lambda () (push 'nav-1 pressed))
                          (etaf-number-gutter :ref 'nav-1)
                          (text "推荐"))
                        (row :ref 'nav-2 :tab-index 0 :number-item t
                             :on-press (lambda () (push 'nav-2 pressed))
                          (etaf-number-gutter :ref 'nav-2)
                          (text "喜欢"))))
                    (column :region '(:id bar :label "控制" :key "b" :direct t :number-mode activate)
                      (etaf-button :ref 'btn-1 :label "播放" :number-item t :cue-fallback "▶"
                                   :on-press (lambda () (push 'btn-1 pressed))))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (etaf-focus rt 'nav-1)
              (etaf-runtime-flush rt)
              (let ((geo-before (etaf-host-ref-geometry rt 'nav-1)))
                (should (string-match-p "1 " (buffer-string)))
                (should (string-match-p "▶" (buffer-string)))
                ;; Switch to bar region via direct key `b'.
                (call-interactively (key-binding (kbd "b") t))
                (etaf-runtime-flush rt)
                ;; Row nav-1 keeps identical x/width geometry even after digit disappears.
                (let ((geo-after (etaf-host-ref-geometry rt 'nav-1)))
                  (should (= (plist-get geo-before :x) (plist-get geo-after :x)))
                  (should (= (plist-get geo-before :width) (plist-get geo-after :width))))
                ;; In bar region, `1' activates btn-1 cleanly.
                (call-interactively (key-binding (kbd "1") t))
                (should (eq (car pressed) 'btn-1))))
            (etaf-unmount rt)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-cues-layer3-action-strip-renders-and-executes ()
  "Layer 3 `etaf-action-strip' renders inline beneath active target and triggers actions."
  (let ((buf (generate-new-buffer " *etaf-ui-l3-test*"))
        (events nil)
        (theme (etaf-ui-theme-tokens '(:bg "#FFFFFF" :fg "#1B1F24" :accent "#D8232A"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-ui-cues-test--themed
              :theme theme
              :body-fn
              (lambda ()
                (etaf-view
                  (column :region '(:id tracks :label "曲目" :key "t" :direct t :number-mode select-actions)
                    (column
                      (row :ref 'song-1 :tab-index 0 :number-item t
                           :item-actions (list
                                          (list "播放" (lambda () (push 'play events)))
                                          (list "收藏" (lambda () (push 'fav events))))
                        (etaf-number-gutter :ref 'song-1)
                        (text "稻香"))
                      (etaf-action-strip :ref 'song-1))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (etaf-focus rt 'song-1)
              (etaf-runtime-flush rt)
              (should-not (string-match-p "ESC 返回" (buffer-string)))
              ;; Press `1' -> opens Layer 3 strip beneath song-1.
              (call-interactively (key-binding (kbd "1") t))
              (etaf-runtime-flush rt)
              (let ((txt (buffer-string)))
                (should (string-match-p "▸" txt))
                (should (string-match-p "播放" txt))
                (should (string-match-p "收藏" txt))
                (should (string-match-p "ESC 返回" txt)))
              ;; Trigger action 2 via public trigger API (same path as clicking pill).
              (etaf-item-actions-trigger 2 rt)
              (etaf-runtime-flush rt)
              (should (eq (car events) 'fav))
              (should-not (string-match-p "ESC 返回" (buffer-string))))
            (etaf-unmount rt)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-cues-modal-dialog-and-dropdown-menu-number-reuse ()
  "Open etaf-dialog and etaf-dropdown-menu own modal 1-9 cues and dispatch directly."
  (let ((buf (generate-new-buffer " *etaf-ui-modal-cue-test*"))
        (dialog-open (etaf-ref t))
        (picked nil)
        (confirmed nil)
        (closed nil)
        (theme (etaf-ui-theme-tokens '(:bg "#191a1c" :fg "#E9ECF1" :accent "#3B82F6"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-ui-cues-test--themed
              :theme theme
              :body-fn
              (lambda ()
                (etaf-view
                  (column :width '(ch 60) :height '(lh 16)
                    (etaf-dropdown-menu
                     :label "菜单"
                     :items '((:key copy :label "复制链接")
                              (:key save :label "保存本地"))
                     :on-select (lambda (k) (push k picked)))
                    (etaf-dialog
                     :open dialog-open
                     :title "确认删除"
                     :close-label "取消"
                     :animated nil
                     :on-close (lambda ()
                                 (setq closed t)
                                 (setf (etaf-value dialog-open) nil))
                     (text "确定删除此项吗？")
                     (slot :name 'footer
                       (etaf-button :label "确认" :variant 'primary :number-item t
                                    :on-press (lambda ()
                                                (setq confirmed t)
                                                (setf (etaf-value dialog-open) nil)))))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (etaf-runtime-flush rt)
              (let ((snap (etaf-key-cues-snapshot rt)))
                (should (plist-get snap :modal-p))
                (should (= (length (plist-get snap :numbers)) 2)))
              ;; Pressing `1' inside open dialog activates Confirm directly.
              (call-interactively (key-binding (kbd "1") t))
              (etaf-runtime-flush rt)
              (should confirmed)
              (should-not (etaf-value dialog-open))
              ;; Open dropdown menu via activating its trigger, then press `2' to pick "保存本地".
              (etaf-focus-next rt)
              (etaf-activate rt)
              (etaf-runtime-flush rt)
              (let ((msnap (etaf-key-cues-snapshot rt)))
                (should (plist-get msnap :modal-p))
                (should (= (length (plist-get msnap :numbers)) 2)))
              (call-interactively (key-binding (kbd "2") t))
              (etaf-runtime-flush rt)
              (should (eq (car picked) 'save)))
            (etaf-unmount rt)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-cues-hint-bar-and-numbered-catalog-widgets ()
  "In `contextual' mode, `etaf-key-hint-bar' and `:numbered t' catalog widgets work together."
  (let ((etaf-key-cue-mode 'contextual)
        (buf (generate-new-buffer " *etaf-ui-numbered-test*"))
        (tab (etaf-ref 'one))
        (seg (etaf-ref 'all))
        (row-hit nil)
        (tree-hit nil)
        (theme (etaf-ui-theme-tokens '(:bg "#191a1c" :fg "#E9ECF1" :accent "#3B82F6"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-ui-cues-test--themed
              :theme theme
              :body-fn
              (lambda ()
                (etaf-view
                  (column :width '(ch 70)
                    (column :region '(:id tabs-reg :label "标签" :key "w" :direct t :number-mode activate)
                      (etaf-tabs
                       :items '((:key one :label "概览")
                                (:key two :label "详情"))
                       :active tab
                       :numbered t
                       :on-change (lambda (k) (etaf-set-value tab k)))
                      (etaf-segmented
                       :value seg
                       :options '((all . "全部") (open . "进行中"))
                       :numbered t
                       :on-change (lambda (k) (etaf-set-value seg k))))
                    (column :region '(:id tbl-reg :label "表格" :key "t" :direct t :number-mode activate)
                      (etaf-table
                       :columns '((:key :name :label "名称" :width 12))
                       :rows '((:id r1 :name "第一行") (:id r2 :name "第二行"))
                       :row-key (lambda (r) (plist-get r :id))
                       :numbered t
                       :on-row-press (lambda (r) (setq row-hit (plist-get r :id)))))
                    (column :region '(:id tree-reg :label "目录" :key "r" :direct t :number-mode activate)
                      (etaf-tree
                       :items '((:key a :label "章节A") (:key b :label "章节B"))
                       :expanded nil
                       :numbered t
                       :on-select (lambda (k) (setq tree-hit k))))
                    (etaf-key-hint-bar :items '(("/" . "搜索")))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (etaf-region-focus 'tabs-reg rt)
              (etaf-runtime-flush rt)
              (let ((txt (buffer-string)))
                (should (string-match-p "\\[w\\]" txt))
                (should (string-match-p "\\[t\\]" txt))
                (should (string-match-p "\\[r\\]" txt))
                (should (string-match-p "搜索" txt))
                (should (string-match-p "跳转" txt)))
              ;; Digit `2' switches tab to `two'; digit `4' switches segmented to `open'.
              (call-interactively (key-binding (kbd "2") t))
              (should (eq (etaf-value tab) 'two))
              (call-interactively (key-binding (kbd "4") t))
              (should (eq (etaf-value seg) 'open))
              ;; Switch to table via direct `t' and press `2' -> triggers second table row.
              (call-interactively (key-binding (kbd "t") t))
              (call-interactively (key-binding (kbd "2") t))
              (should (eq row-hit 'r2))
              ;; Switch to tree via direct `r' and press `2' -> selects leaf `b'.
              (call-interactively (key-binding (kbd "r") t))
              (call-interactively (key-binding (kbd "2") t))
              (should (eq tree-hit 'b)))
            (etaf-unmount rt)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-key-help-palette-bridge-and-resizer-focus ()
  "Pressing `P' in `etaf-key-help' closes help and launches `etaf-palette'; `etaf-pane-resizer' highlights on focus."
  (let ((buf (generate-new-buffer " *etaf-ui-help-bridge-test*"))
        (ran nil)
        (width-ref (etaf-ref 120))
        (theme (etaf-ui-theme-tokens '(:bg "#191a1c" :fg "#E9ECF1" :accent "#3B82F6"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-ui-cues-test--themed
              :theme theme
              :body-fn
              (lambda ()
                (etaf-view
                  (column :width '(ch 70) :height '(lh 14)
                          :keys (list (list "g" (lambda () (push 'refreshed ran)) "刷新数据"))
                    (flex :flex-direction 'row :height '(lh 6) :width 'stretch
                      (box :width '(px 120) :ref 'left-btn :tab-index 0 "左栏")
                      (etaf-pane-resizer :ref 'split-bar :size width-ref
                                         :background "#222428"
                                         :on-change (lambda (w) (etaf-set-value width-ref w)))
                      (box :flex-grow 1 "右栏"))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              ;; 1. Resizer accepts focus and preserves geometry while stepping width.
              (etaf-focus rt 'split-bar)
              (let ((geo-before (etaf-host-ref-geometry rt 'split-bar)))
                (call-interactively (key-binding (kbd "<right>") t))
                (should (> (etaf-value width-ref) 120))
                (should (= (plist-get (etaf-host-ref-geometry rt 'split-bar) :width)
                           (plist-get geo-before :width))))
              ;; 2. Opening `?' help shows `P 命令面板', and pressing `P' closes help
              ;;    and executes the chosen command via `etaf-palette'.
              (etaf-focus rt 'left-btn)
              (etaf-help rt)
              (should (string-match-p "命令面板" (buffer-string)))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (_prompt collection &rest _)
                           (should (member "刷新数据" (all-completions "" collection)))
                           "刷新数据")))
                (call-interactively (key-binding (kbd "P") t)))
              (should (equal ran '(refreshed)))
              (should-not (string-match-p "快捷键 · 只读" (buffer-string))))
            (etaf-unmount rt)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(ert-deftest etaf-ui-composites-are-one-tab-stop-entered-at-the-selection ()
  "Tabs are one Tab stop entered at the active tab; arrows move inside."
  (let ((buffer-name " *etaf-ui-composite-keys*") changes)
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (column
             (etaf-button :label "Before" :ref 'before :on-press #'ignore)
             (etaf-tabs :items '((:key a :label "Alpha" :ref tab-a)
                                 (:key b :label "Beta" :ref tab-b)
                                 (:key c :label "Gamma" :ref tab-c))
                        :active 'b
                        :on-change (lambda (key) (push key changes)))
             (etaf-button :label "After" :ref 'after :on-press #'ignore))))
          (with-current-buffer buffer-name
            (let ((runtime (etaf-runtime-for-buffer buffer-name)))
              (etaf-focus runtime 'before)
              (etaf-focus-next runtime)
              (should (eq (etaf-focused-host-ref runtime) 'tab-b))
              (call-interactively (key-binding (kbd "<right>") t))
              (should (eq (etaf-focused-host-ref runtime) 'tab-c))
              (call-interactively (key-binding (kbd "C-b") t))
              (should (eq (etaf-focused-host-ref runtime) 'tab-b))
              (etaf-focus-next runtime)
              (should (eq (etaf-focused-host-ref runtime) 'after))
              (etaf-focus-previous runtime)
              (should (eq (etaf-focused-host-ref runtime) 'tab-b))
              (should-not changes))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-tree-branches-open-right-and-close-left ()
  "A focused tree branch expands with Right and collapses with Left."
  (let ((buffer-name " *etaf-ui-tree-keys*") (expanded (etaf-ref nil)))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-tree :items '((:key src :label "src"
                                 :children ((:key main :label "main.el"))))
                       :expanded expanded
                       :on-toggle (lambda (keys) (etaf-set-value expanded keys)))))
          (with-current-buffer buffer-name
            (let ((runtime (etaf-runtime-for-buffer buffer-name)))
              (etaf-focus-next runtime)
              (call-interactively (key-binding (kbd "<right>") t))
              (etaf-runtime-flush runtime)
              (should (equal (etaf-value expanded) '(src)))
              (etaf-focus-next runtime)
              (etaf-focus-previous runtime)
              (call-interactively (key-binding (kbd "<left>") t))
              (should (null (etaf-value expanded))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-cues-hold-mode-clean-rest-and-peek-overlays ()
  "Default `hold' mode keeps Layer 1 badges, hides gutters/hint-bar at rest, and peeks via overlays."
  (let ((etaf-key-cue-mode 'hold)
        (buf (generate-new-buffer " *etaf-ui-hold-cue-test*"))
        (pressed nil)
        (theme (etaf-ui-theme-tokens '(:bg "#191a1c" :fg "#E9ECF1" :accent "#3B82F6"))))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
             (etaf-ui-cues-test--themed
              :theme theme
              :body-fn
              (lambda ()
                (etaf-view
                  (column :width '(ch 50)
                    (etaf-panel :title "导航" :region-id 'nav :region-key "w"
                      (column :region '(:id nav :label "导航" :key "w" :direct t :number-mode activate)
                        (row :ref 'nav-1 :tab-index 0 :number-item t
                             :on-press (lambda () (push 'nav-1 pressed))
                          (etaf-number-gutter :ref 'nav-1)
                          (text "推荐"))
                        (row :ref 'nav-2 :tab-index 0 :number-item t
                             :on-press (lambda () (push 'nav-2 pressed))
                          (etaf-number-gutter :ref 'nav-2)
                          (text "喜欢"))))
                    (etaf-key-hint-bar :items '(("/" . "搜索")))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (with-current-buffer buf
              (etaf-focus rt 'nav-1)
              (etaf-runtime-flush rt)
              (let ((txt (buffer-string))
                    (snap (etaf-key-cues-snapshot rt)))
                ;; Layer 1 region badge stays visible at rest.
                (should (plist-get snap :regions-visible-p))
                (should (string-match-p "w" txt))
                ;; Layer 2 inline gutter digits and bottom hint bar stay clean at rest.
                (should-not (plist-get snap :visible-p))
                (should-not (string-match-p "1 推荐" txt))
                (should-not (string-match-p "跳转" txt))
                (should (null (cl-remove-if-not
                               (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                               (overlays-in (point-min) (point-max))))))
              ;; Pressing region key `w' reveals floating overlays without shifting text.
              (let ((geo-before (etaf-host-ref-geometry rt 'nav-1)))
                (call-interactively (key-binding (kbd "w") t))
                (should (plist-get (etaf-key-cues-snapshot rt) :peeking-p))
                (should (>= (length (cl-remove-if-not
                                     (lambda (ov) (overlay-get ov 'etaf-cue-overlay))
                                     (overlays-in (point-min) (point-max))))
                            2))
                (should (equal (etaf-host-ref-geometry rt 'nav-1) geo-before))
                ;; Pressing `2' still executes nav-2 cleanly.
                (call-interactively (key-binding (kbd "2") t))
                (should (eq (car pressed) 'nav-2))))
            (etaf-unmount rt)))
      (when (buffer-live-p buf) (kill-buffer buf)))))

(provide 'etaf-ui-cues-tests)
;;; etaf-ui-cues-tests.el ends here
