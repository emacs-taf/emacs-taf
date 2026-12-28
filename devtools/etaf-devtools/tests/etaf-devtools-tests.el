;;; etaf-devtools-tests.el --- Public API acceptance tests for etaf-devtools -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Public-API acceptance scenarios covering `etaf-devtools-open',
;; `etaf-devtools-close', `etaf-devtools-highlight-updates',
;; `etaf-devtools-toggle-dock', `etaf-devtools-create', `etaf-devtools-view',
;; `etaf-devtools-dispose', `etaf-devtools-doctor', and virtualized Host tree
;; O(viewport) mounting + keyboard auto-scroll.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-devtools)

(etaf-define-component etaf-dt-test-widget (&key (label "Item"))
  :bindings ((count (etaf-ref 3 :name 'count))
             (flag (etaf-ref nil :name 'flag))
             (summary (etaf-computed
                       (lambda ()
                         (format "%s=%d(%s)" label (etaf-value count)
                                 (etaf-value flag)))
                       :name 'summary)))
  :styles (("&.demo-card" :padding ((lh 1) (ch 2))
            :color "#ffffff" :background-color "#2e3a40"))
  :view (box :id "demo-box" :class "demo-card" :ref 'demo-card
             :border-top-width '(px 1) :border-top-style 'solid :border-top-color "#444e53"
             :border-bottom-width '(px 1) :border-bottom-style 'solid :border-bottom-color "#444e53"
             :border-left-width '(px 1) :border-left-style 'solid :border-left-color "#444e53"
             :border-right-width '(px 1) :border-right-style 'solid :border-right-color "#444e53"
             :tab-index 0
             :aria-label "Demo Card"
             :on-press (lambda () (etaf-update-value count #'1+))
             (text :ref 'demo-text (expr (etaf-value summary)))))

(defun etaf-dt-test--mount-target (name)
  "Mount a sample ETAF target application in buffer NAME and return its Runtime."
  (let* ((buf (generate-new-buffer name))
         (view (etaf-view
                (column :width '(ch 50)
                        :region '(:id workspace :label "Workspace"
                                      :key ?w :enter demo-card)
                        :keys `(("z" ,(lambda () nil) "Sample Key"))
                        (etaf-dt-test-widget :label "Alpha")))))
    (etaf-mount buf view '(:viewport-width 420 :viewport-height 24))
    (etaf-runtime-for-buffer buf)))

(defun etaf-dt-test--cleanup-target (rt)
  "Safely unmount target RT and kill its buffer."
  (let ((buf (and rt (etaf-runtime-buffer rt))))
    (when (and rt (etaf-runtime-mounted-p rt))
      (etaf-unmount rt))
    (when (buffer-live-p buf)
      (kill-buffer buf))))

(defun etaf-dt-test--plain (buffer)
  "Return plain text of BUFFER without text properties."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun etaf-dt-test--count-dt-overlays (buffer)
  "Return number of `etaf-devtools-overlay' overlays currently in BUFFER."
  (with-current-buffer buffer
    (cl-count-if (lambda (ov) (overlay-get ov 'etaf-devtools-overlay))
                 (overlays-in (point-min) (point-max)))))

(ert-deftest etaf-devtools-open-renders-target-and-excludes-self ()
  "Opening DevTools attaches to the target, shows tree/styles and skips itself."
  (let ((etaf-devtools-use-posframe nil)
        (target-rt (etaf-dt-test--mount-target " *dt-target-1*")))
    (unwind-protect
        (progn
          (etaf-devtools-open target-rt)
          (let* ((dt-buf (get-buffer "*etaf-devtools*"))
                 (dt-rt (and dt-buf (etaf-runtime-for-buffer dt-buf))))
            (should (buffer-live-p dt-buf))
            (should (and dt-rt (etaf-runtime-mounted-p dt-rt)))
            (etaf-runtime-refit dt-rt 640 32)
            (let ((text (etaf-dt-test--plain dt-buf)))
              (should (string-match-p "dt-target-1" text))
              (should (string-match-p "etaf-dt-test-widget" text))
              (should (string-match-p "ECSS" text))
              (with-current-buffer dt-buf
                (execute-kbd-macro "6"))
              (let ((rt-text (etaf-dt-test--plain dt-buf)))
                (should (string-match-p "dt-target-1" rt-text))
                (should-not (string-match-p "\\*etaf-devtools\\*.*rev:"
                                            rt-text))))))
      (etaf-devtools-close)
      (etaf-dt-test--cleanup-target target-rt))))

(ert-deftest etaf-devtools-tabs-and-responsive-viewports-render-cleanly ()
  "All 6 tabs render cleanly across wide, medium and narrow viewports."
  (let ((etaf-devtools-use-posframe nil)
        (target-rt (etaf-dt-test--mount-target " *dt-target-2*")))
    (unwind-protect
        (progn
          (etaf-devtools-open target-rt)
          (let* ((dt-buf (get-buffer "*etaf-devtools*"))
                 (dt-rt (etaf-runtime-for-buffer dt-buf)))
            (dolist (vp '((1100 . 34) (640 . 30) (400 . 20)))
              (etaf-runtime-refit dt-rt (car vp) (cdr vp))
              (with-current-buffer dt-buf
                (dolist (key '("1" "2" "3" "4" "5" "6"))
                  (execute-kbd-macro key))))
            (etaf-runtime-refit dt-rt 960 32)
            (with-current-buffer dt-buf
              (execute-kbd-macro "3"))
            (let ((state-txt (etaf-dt-test--plain dt-buf)))
              (should (string-match-p "etaf-dt-test-widget" state-txt))
              (should (string-match-p "count" state-txt))
              (should (string-match-p "summary" state-txt)))
            (with-current-buffer dt-buf
              (execute-kbd-macro "5"))
            (let ((keys-txt (etaf-dt-test--plain dt-buf)))
              (should (string-match-p "Tab Focus Stops" keys-txt))
              (should (string-match-p "workspace" keys-txt)))))
      (etaf-devtools-close)
      (etaf-dt-test--cleanup-target target-rt))))

(ert-deftest etaf-devtools-highlight-updates-is-zero-distortion-and-cleans-up ()
  "Highlight Updates flashes via read-only overlays without touching revision."
  (let* ((etaf-devtools-use-posframe nil)
         (target-rt (etaf-dt-test--mount-target " *dt-target-3*"))
         (target-buf (etaf-runtime-buffer target-rt)))
    (unwind-protect
        (progn
          (should (etaf-devtools-highlight-updates 1 target-rt))
          (let ((rev-before (etaf-runtime-revision target-rt))
                (text-before (etaf-dt-test--plain target-buf)))
            (etaf-dispatch-event target-rt 'demo-card 'press)
            (let ((rev-after (etaf-runtime-revision target-rt))
                  (text-after (etaf-dt-test--plain target-buf))
                  (ov-count (etaf-dt-test--count-dt-overlays target-buf)))
              (should (= rev-after (1+ rev-before)))
              (should (string-match-p "Alpha=4" text-after))
              (should-not (equal text-before text-after))
              (should (> ov-count 0))))
          (should-not (etaf-devtools-highlight-updates 0 target-rt))
          (should (= 0 (etaf-dt-test--count-dt-overlays target-buf))))
      (etaf-devtools-close)
      (etaf-dt-test--cleanup-target target-rt))))

(ert-deftest etaf-devtools-live-ref-edit-and-viewport-qa-drive-target ()
  "Controlled ref mutation updates target output and QA viewport refit works."
  (let* ((etaf-devtools-use-posframe nil)
         (target-rt (etaf-dt-test--mount-target " *dt-target-4*"))
         (target-buf (etaf-runtime-buffer target-rt)))
    (unwind-protect
        (progn
          (etaf-devtools-open target-rt)
          (let* ((dt-buf (get-buffer "*etaf-devtools*"))
                 (tree (etaf-runtime-inspect-tree target-rt))
                 (comp (cl-labels
                           ((find-c (ns)
                              (cl-loop
                               for n in ns
                               for hit = (if (and (eq (plist-get n :kind)
                                                      'component)
                                                  (eq (plist-get n :name)
                                                      'etaf-dt-test-widget))
                                             n
                                           (find-c (plist-get n :children)))
                               when hit return hit)))
                         (find-c tree))))
            (should comp)
            (should (etaf-runtime-set-component-binding
                     target-rt (plist-get comp :id) 'count 99))
            (should (string-match-p "Alpha=99" (etaf-dt-test--plain target-buf)))
            (with-current-buffer dt-buf
              (execute-kbd-macro "W"))
            (let ((vp (etaf-runtime-viewport target-rt)))
              (should (= (car vp) 1280))
              (should (= (cdr vp) 42)))))
      (etaf-devtools-close)
      (etaf-dt-test--cleanup-target target-rt))))

(ert-deftest etaf-devtools-headless-session-survives-target-unmount-and-doctor ()
  "Headless create/view/dispose handles target unmount cleanly and doctor passes."
  (let* ((etaf-devtools-use-posframe nil)
         (target-rt (etaf-dt-test--mount-target " *dt-target-5*"))
         (target-buf (etaf-runtime-buffer target-rt))
         (host-buf (generate-new-buffer " *dt-headless*"))
         (session (etaf-devtools-create target-rt)))
    (unwind-protect
        (progn
          (etaf-mount host-buf (etaf-devtools-view session)
                      '(:viewport-width 680 :viewport-height 26))
          (should (string-match-p "dt-target-5" (etaf-dt-test--plain host-buf)))
          (etaf-unmount target-rt)
          (kill-buffer target-buf)
          (sleep-for 0.08)
          (let ((doc (etaf-devtools-doctor)))
            (should (eq (plist-get doc :package) 'etaf-devtools))
            (should (plist-get doc :ready))
            (should (plist-get doc :required))
            (dolist (entry (append (plist-get doc :required)
                                   (plist-get doc :optional)))
              (should (= (length entry) 3))
              (should (stringp (nth 0 entry)))
              (should (booleanp (nth 1 entry)))
              (should (stringp (nth 2 entry))))
            (should (cl-every #'cadr (plist-get doc :required)))))
      (etaf-devtools-dispose session)
      (when (buffer-live-p host-buf)
        (let ((hrt (etaf-runtime-for-buffer host-buf)))
          (when (and hrt (etaf-runtime-mounted-p hrt))
            (etaf-unmount hrt)))
        (kill-buffer host-buf))
      (etaf-dt-test--cleanup-target target-rt))))

(ert-deftest etaf-devtools-b13-perf-refresh-never-blocks-on-sync-pmset ()
  "B-13: Perf tab refresh filters operations without calling `call-process'."
  (let* ((etaf-devtools-use-posframe nil)
         (target-rt (etaf-dt-test--mount-target " *dt-target-b13*"))
         (sync-calls 0))
    (unwind-protect
        (cl-letf (((symbol-function 'call-process)
                   (lambda (&rest _) (cl-incf sync-calls) 0)))
          (etaf-devtools-open target-rt)
          (let ((dt-buf (get-buffer "*etaf-devtools*")))
            (with-current-buffer dt-buf
              (execute-kbd-macro "4"))
            (dotimes (_ 3)
              (etaf-dispatch-event target-rt 'demo-card 'press))
            (should (= sync-calls 0))
            (should (< (etaf-color-luminance "#263238") 0.18))
            (should (> (etaf-color-luminance "#ffffff") 0.99))))
      (etaf-devtools-close)
      (etaf-dt-test--cleanup-target target-rt))))

(ert-deftest etaf-devtools-virtualized-tree-mounts-viewport-and-scrolls-on-jk ()
  "1,100+ Host tree rows mount O(viewport) rows in `etaf-devtools' and scroll on `j'."
  (let* ((etaf-devtools-use-posframe nil)
         (target-buf (generate-new-buffer " *dt-target-1100*"))
         (kids (cl-loop for i from 1 to 560
                        collect (etaf-node
                                 'box (list :id (format "bulk-row-%04d" i))
                                 (list (etaf-node
                                        'text nil
                                        (list (format "BulkNode-%04d" i)))))))
         (view (etaf-node 'column '(:id "bulk-root" :width (ch 60)) kids)))
    (etaf-mount target-buf view '(:viewport-width 480 :viewport-height 24))
    (let ((target-rt (etaf-runtime-for-buffer target-buf)))
      (unwind-protect
          (progn
            (etaf-devtools-open target-rt)
            (let* ((dt-buf (get-buffer "*etaf-devtools*"))
                   (dt-rt (etaf-runtime-for-buffer dt-buf)))
              (etaf-runtime-refit dt-rt 680 30)
              (let* ((txt0 (etaf-dt-test--plain dt-buf))
                     (mounted-rows
                      (1- (length (split-string txt0 "bulk-row-")))))
                ;; 560 box hosts + 560 text hosts (> 1,100 tree rows),
                ;; yet only O(viewport) rows are mounted in DevTools!
                (should (string-match-p "bulk-row-0001" txt0))
                (should-not (string-match-p "bulk-row-0500" txt0))
                (should (< mounted-rows 60)))
              ;; Step down 80 nodes via `j' and verify active node auto-scrolls into view
              (with-current-buffer dt-buf
                (dotimes (_ 80)
                  (execute-kbd-macro "j")))
              (let* ((txt1 (etaf-dt-test--plain dt-buf))
                     (mounted-after
                      (1- (length (split-string txt1 "bulk-row-")))))
                (should (string-match-p "bulk-row-0040" txt1))
                (should-not (string-match-p "bulk-row-0001" txt1))
                (should (< mounted-after 60)))))
        (etaf-devtools-close)
        (etaf-dt-test--cleanup-target target-rt)))))

(etaf-define-component etaf-dt-test-longref-widget ()
  :bindings ((long-str (etaf-ref (make-string 110 ?x) :name 'long-str)))
  :view (box :id "contrast-card" :background-color "#101010"
             :padding '((lh 0) (ch 1))
             (text :id "contrast-txt" :color "#ffffff"
                   (expr (etaf-value long-str)))))

(ert-deftest etaf-devtools-viewport-revert-picker-unmount-and-isolation ()
  "Verify QA viewport revert, picker unmount safety, hidden-skip, and overlay scope."
  (let* ((etaf-devtools-use-posframe nil)
         (rt1 (etaf-dt-test--mount-target " *dt-iso-1*"))
         (buf1 (etaf-runtime-buffer rt1))
         (buf2 (generate-new-buffer " *dt-iso-2*"))
         (rt2 nil)
         (standalone nil)
         (host-buf (generate-new-buffer " *dt-iso-standalone*")))
    (etaf-mount buf2 (etaf-view (etaf-dt-test-longref-widget))
                '(:viewport-width 420 :viewport-height 24))
    (setq rt2 (etaf-runtime-for-buffer buf2))
    (unwind-protect
        (progn
          ;; 1. Simulated QA viewport reverts cleanly when DevTools closes.
          (etaf-devtools-open rt1)
          (let ((dt-buf (get-buffer "*etaf-devtools*")))
            (with-current-buffer dt-buf
              (execute-kbd-macro "W"))
            (should (= (car (etaf-runtime-viewport rt1)) 1280))
            ;; Standalone session dispose must NOT wipe active session's overlays.
            (with-current-buffer dt-buf
              (execute-kbd-macro "v"))
            (should (> (etaf-dt-test--count-dt-overlays buf1) 0))
            (setq standalone (etaf-devtools-create rt2))
            (etaf-mount host-buf (etaf-devtools-view standalone)
                        '(:viewport-width 680 :viewport-height 24))
            (etaf-devtools-dispose standalone)
            (setq standalone nil)
            (should (> (etaf-dt-test--count-dt-overlays buf1) 0))
            ;; 2. Hidden DevTools skips expensive etaf-runtime-inspect-tree on commits.
            (let ((inspect-calls 0)
                  (orig-inspect (symbol-function 'etaf-runtime-inspect-tree)))
              (save-window-excursion
                (when-let* ((dwin (get-buffer-window dt-buf t)))
                  (if (eq (window-deletable-p dwin) t)
                      (delete-window dwin)
                    (set-window-buffer dwin buf1)))
                (cl-letf (((symbol-function 'etaf-runtime-inspect-tree)
                           (lambda (&rest args)
                             (cl-incf inspect-calls)
                             (apply orig-inspect args))))
                  (etaf-dispatch-event rt1 'demo-card 'press)
                  (sleep-for 0.08)
                  (should (= inspect-calls 0))))))
          ;; Closing DevTools reverts simulated QA viewport on rt1.
          (etaf-devtools-close)
          (should-not (= (car (etaf-runtime-viewport rt1)) 1280))
          ;; 3. Picker cancels cleanly if target unmounts mid-pick.
          (etaf-devtools-inspect rt2)
          (etaf-unmount rt2)
          (kill-buffer buf2)
          (setq rt2 nil)
          ;; Global transient picker keymap must no longer trap keys.
          (should-not overriding-terminal-local-map))
      (when standalone (etaf-devtools-dispose standalone))
      (etaf-devtools-close)
      (when (buffer-live-p host-buf)
        (let ((hrt (etaf-runtime-for-buffer host-buf)))
          (when (and hrt (etaf-runtime-mounted-p hrt)) (etaf-unmount hrt)))
        (kill-buffer host-buf))
      (etaf-dt-test--cleanup-target rt1)
      (when rt2 (etaf-dt-test--cleanup-target rt2))
      (when (buffer-live-p buf2) (kill-buffer buf2)))))

(ert-deftest etaf-devtools-wcag-ancestor-bg-and-perf-clear-scoping ()
  "WCAG contrast walks target ancestor bg; Perf Clear keeps unrelated ops."
  (let* ((etaf-devtools-use-posframe nil)
         (buf-a (generate-new-buffer " *dt-wcag-a*"))
         (buf-b (generate-new-buffer " *dt-perf-b*"))
         (rt-a nil)
         (rt-b nil))
    (etaf-mount buf-a (etaf-view (etaf-dt-test-longref-widget))
                '(:viewport-width 480 :viewport-height 20))
    (etaf-mount buf-b (etaf-view (etaf-dt-test-widget :label "Other"))
                '(:viewport-width 420 :viewport-height 20))
    (setq rt-a (etaf-runtime-for-buffer buf-a)
          rt-b (etaf-runtime-for-buffer buf-b))
    (unwind-protect
        (progn
          ;; Record an operation on unrelated rt-b.
          (etaf-performance-clear)
          (etaf-performance-start rt-b)
          (etaf-dispatch-event rt-b 'demo-card 'press)
          (etaf-performance-stop rt-b)
          (let ((b-count-before (length (etaf-performance-records))))
            (should (> b-count-before 0))
            (etaf-devtools-open rt-a)
            (let* ((dt-buf (get-buffer "*etaf-devtools*"))
                   (dt-rt (etaf-runtime-for-buffer dt-buf)))
              (etaf-runtime-refit dt-rt 960 32)
              ;; Step down to transparent text node inside #101010 card -> WCAG ~19.1 ✓
              (with-current-buffer dt-buf
                (execute-kbd-macro "j")
                (execute-kbd-macro "j")
                (execute-kbd-macro "2"))
              (let ((styles-txt (etaf-dt-test--plain dt-buf)))
                (should (string-match-p "WCAG 19\\.[0-9] ✓" styles-txt)))
              ;; Switch to State tab and trigger Edit on 110-char long-str ref ->
              ;; inline editor must NOT contain truncated `…' and applying keeps full length.
              (with-current-buffer dt-buf
                (execute-kbd-macro "3"))
              (let* ((st-tree (etaf-runtime-inspect-tree dt-rt))
                     (find-parent-by-text
                      (lambda (ns target-txt)
                        (cl-labels
                            ((walk (nodes parent)
                               (cl-loop
                                for n in nodes
                                for hit = (if (and (eq (plist-get n :kind) 'host)
                                                   (equal (plist-get n :text-preview)
                                                          target-txt))
                                              parent
                                            (walk (plist-get n :children)
                                                  (if (eq (plist-get n :kind) 'host)
                                                      (plist-get n :id)
                                                    parent)))
                                when hit return hit)))
                          (walk ns nil))))
                     (edit-btn (funcall find-parent-by-text st-tree "\"编辑\"")))
                (should edit-btn)
                (etaf-runtime-trigger-host-press dt-rt edit-btn)
                (let* ((ed-tree (etaf-runtime-inspect-tree dt-rt))
                       (apply-btn (funcall find-parent-by-text ed-tree "\"应用\"")))
                  (should apply-btn)
                  (etaf-runtime-trigger-host-press dt-rt apply-btn)
                  ;; Applying the untouched draft preserves all 110 characters without `…'.
                  (should (string-search (make-string 110 ?x)
                                         (etaf-dt-test--plain buf-a)))))
              ;; Switch to Perf tab, press Clear button -> unrelated rt-b records survive!
              (with-current-buffer dt-buf
                (execute-kbd-macro "4"))
              (let* ((tree (etaf-runtime-inspect-tree dt-rt))
                     (clear-id
                      (cl-labels
                          ((find-btn (ns)
                             (cl-loop for n in ns
                                      for hit = (if (and (eq (plist-get n :kind) 'host)
                                                         (equal (plist-get n :text-preview)
                                                                "\"清空\""))
                                                    (plist-get n :id)
                                                  (find-btn (plist-get n :children)))
                                      when hit return hit)))
                        (find-btn tree))))
                (when clear-id
                  (let* ((parent-id
                          (cl-labels
                              ((find-p (ns parent)
                                 (cl-loop for n in ns
                                          for hit = (if (and (eq (plist-get n :kind) 'host)
                                                             (eql (plist-get n :id) clear-id))
                                                        parent
                                                      (find-p (plist-get n :children)
                                                              (if (eq (plist-get n :kind) 'host)
                                                                  (plist-get n :id)
                                                                parent)))
                                          when hit return hit)))
                            (find-p tree nil))))
                    (when parent-id
                      (etaf-runtime-trigger-host-press dt-rt parent-id)))))
              (should (= (length (etaf-performance-records)) b-count-before)))))
      (etaf-devtools-close)
      (etaf-performance-clear)
      (etaf-dt-test--cleanup-target rt-a)
      (etaf-dt-test--cleanup-target rt-b))))

(provide 'etaf-devtools-tests)
;;; etaf-devtools-tests.el ends here
