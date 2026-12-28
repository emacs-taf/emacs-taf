;;; etaf-ui-regression-tests.el --- Regression tests for etaf-ui fixes -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Public-API ERT regression tests covering color token resolution, virtual
;; list sync/anchors, sheet multi-line/isolation fixes, chart & spinner
;; reactivity, range gestures, floating surfaces, inputs, tables, trees,
;; avatars, braille charts and icon fallbacks.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-ui)

(defun etaf-ui-reg--buf-text (buf)
  "Return plain text of BUF."
  (with-current-buffer buf
    (buffer-substring-no-properties (point-min) (point-max))))

(defun etaf-ui-reg--unmount-kill (buf)
  "Unmount any ETAF runtime on BUF and kill BUF if live."
  (when (buffer-live-p buf)
    (when-let* ((rt (etaf-runtime-for-buffer buf)))
      (etaf-unmount rt))
    (kill-buffer buf)))

(defun etaf-ui-reg--find-host-by-class (rt class-re)
  "Return the first `(REF . PROPS)' entry in RT whose :class matches CLASS-RE."
  (cl-find-if
   (lambda (entry)
     (let ((cls (plist-get (cdr entry) :class)))
       (and (stringp cls) (string-match-p class-re cls))))
   (etaf-runtime-host-props-entries rt)))

(defun etaf-ui-reg--find-host-by-label (rt label)
  "Return the first REF in RT whose :aria-label equals LABEL."
  (car (cl-find-if
        (lambda (entry)
          (equal label (plist-get (cdr entry) :aria-label)))
        (etaf-runtime-host-props-entries rt))))

;;; 1. Deferred theme-token color math

(etaf-define-component etaf-ui-reg--themed-keycaps (&key tokens)
  "Mount keycap variants under TOKENS."
  :setup (etaf-theme-provide tokens)
  :render
  (etaf-view
   (column :width '(ch 40)
     (etaf-ui-keycap :text "o" :variant 'outline :label "Out")
     (etaf-ui-keycap :text "f" :variant 'filled :label "Fill")
     (etaf-ui-keycap :text "d" :variant 'outline :disabled t :label "Dis"))))

(ert-deftest etaf-ui-reg-keycap-resolves-theme-colors ()
  "Keycap color math resolves tokens to concrete distinct `#RRGGBB' colors."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-keycap*"))
        (tokens '(:ui-fg "#102030" :ui-bg "#F8FAFC"
                  :ui-muted-fg "#556677" :ui-accent "#2563EB")))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-view (etaf-ui-reg--themed-keycaps :tokens tokens)))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (entries (etaf-runtime-host-props-entries rt))
                 (outline-cap
                  (cl-find-if
                   (lambda (e)
                     (equal "etaf-keycap-cap outline" (plist-get (cdr e) :class)))
                   entries))
                 (filled-cap
                  (cl-find-if
                   (lambda (e)
                     (equal "etaf-keycap-cap filled" (plist-get (cdr e) :class)))
                   entries))
                 (edge (plist-get (cdr outline-cap) :border-color))
                 (fill (plist-get (cdr filled-cap) :background-color))
                 (text-colors
                  (cl-loop for e in entries
                           when (equal "etaf-keycap-text"
                                       (plist-get (cdr e) :class))
                           collect (plist-get (cdr e) :color))))
            (should (stringp edge))
            (should (string-prefix-p "#" edge))
            (should-not (equal (upcase edge) "#F8FAFC"))
            (should (stringp fill))
            (should (string-prefix-p "#" fill))
            (should-not (equal (upcase fill) "#F8FAFC"))
            (should (= (length text-colors) 3))
            (should (cl-every #'stringp text-colors))
            ;; Disabled keycap text is dimmed (distinct from both fg and bg).
            (let ((dis-ink (nth 2 text-colors)))
              (should-not (equal (upcase dis-ink) "#102030"))
              (should-not (equal (upcase dis-ink) "#F8FAFC")))))
      (etaf-ui-reg--unmount-kill buf))))

(etaf-define-component etaf-ui-reg--themed-bars (&key tokens)
  "Mount status-bar and edge-tabs under TOKENS with bright accent."
  :setup (etaf-theme-provide tokens)
  :render
  (etaf-view
   (column :width '(ch 60)
     (etaf-ui-status-bar :mode "normal" :keys '(("q" . "Quit")))
     (etaf-ui-edge-tabs :items '((:key a :label "Alpha") (:key b :label "Beta"))
                        :active 'a :on-change #'ignore
       (text "Body")))))

(ert-deftest etaf-ui-reg-status-bar-and-edge-tabs-compute-legible-fg ()
  "Status bar mode chip and selected edge tab compute legible `#RRGGBB' ink."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-bars*"))
        (tokens '(:ui-panel-bg "#FFFDF8" :ui-panel-fg "#252A2E"
                  :ui-panel-border "#687386" :ui-muted-fg "#526174"
                  :ui-accent "#FACC15")))
    (unwind-protect
        (progn
          (etaf-mount buf (etaf-view (etaf-ui-reg--themed-bars :tokens tokens)))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (mode-box (etaf-ui-reg--find-host-by-class
                            rt "\\`etaf-status-bar-mode\\'"))
                 (sel-tab (etaf-ui-reg--find-host-by-class
                           rt "etaf-edge-tab selected"))
                 (mode-fg (plist-get (cdr mode-box) :color))
                 (tab-fg (plist-get (cdr sel-tab) :color)))
            (should (stringp mode-fg))
            (should (stringp tab-fg))
            (should (>= (etaf-color-contrast mode-fg "#FACC15") 4.5))
            (should (>= (etaf-color-contrast tab-fg "#FACC15") 4.5))))
      (etaf-ui-reg--unmount-kill buf))))

;;; 2. Virtual list

(ert-deftest etaf-ui-reg-vlist-external-selected-key-keeps-viewport-synced ()
  "External :selected-key change syncs scroll-ref so re-renders stay anchored."
  (let* ((buf (generate-new-buffer " *etaf-ui-reg-vlist-sel*"))
         (items (cl-loop for i below 200
                         collect (list :key i :title (format "Item-%03d" i))))
         (sel (etaf-ref 0))
         (tick (etaf-ref 0)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (lambda ()
             (let ((v (etaf-value tick)))
               (etaf-view
                (etaf-ui-virtual-list
                 :ref 'vl :items items :item-height 1 :height 10 :overscan 2
                 :selected-key sel
                 :render-item
                 (lambda (it _i s)
                   (etaf-node 'box '(:height (lh 1) :width stretch)
                              (list (format "%s%s-t%d"
                                            (if s ">" " ")
                                            (plist-get it :title) v)))))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (etaf-set-value sel 120)
            (etaf-runtime-flush rt)
            (should (> (etaf-scroll-offset rt 'vl) 0))
            (should (string-match-p ">Item-120-t0" (etaf-ui-reg--buf-text buf)))
            ;; Unrelated parent re-render must NOT reset window to offset 0!
            (etaf-set-value tick 1)
            (etaf-runtime-flush rt)
            (should (string-match-p ">Item-120-t1" (etaf-ui-reg--buf-text buf)))))
      (etaf-ui-reg--unmount-kill buf))))

(ert-deftest etaf-ui-reg-vlist-default-height-stretch-and-scroll-anchors ()
  "Default nil :height gets stretch flex props; nil and bottom anchors work."
  (let* ((buf (generate-new-buffer " *etaf-ui-reg-vlist-anc*"))
         (items (cl-loop for i below 40
                         collect (list :key i
                                       :lines (if (= (% i 2) 0) 3 1)
                                       :title (format "Row-%02d" i)))))
    (unwind-protect
        (progn
          ;; Default :height nil matches explicit :height 'stretch.
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 40) :height '(lh 10)
              (etaf-ui-virtual-list
               :ref 'vl-def :items items :item-height 1
               :render-item (lambda (it _i _s)
                              (etaf-node 'box '(:height (lh 1))
                                         (list (plist-get it :title))))))))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (props (etaf-runtime-host-props-for rt 'vl-def)))
            (should (eq (plist-get props :height) 'stretch))
            (should (equal (plist-get props :flex-grow) 1))
            (should (equal (plist-get props :flex-basis) '(lh 0))))
          (etaf-unmount (etaf-runtime-for-buffer buf))
          ;; Compare :scroll-anchor nil vs 'bottom when scrolling to mid-list.
          (cl-flet ((scroll-after-measure (anchor)
                      (let ((b (generate-new-buffer " *etaf-ui-reg-vlist-a*")))
                        (unwind-protect
                            (progn
                              (etaf-mount
                               b
                               (etaf-view
                                (etaf-ui-virtual-list
                                 :ref 'vla :items items :estimate-height 1
                                 :height 10 :overscan 2 :scroll-anchor anchor
                                 :render-item
                                 (lambda (it _i _s)
                                   (etaf-node
                                    'column '(:width stretch :item-gap (lh 0))
                                    (cl-loop for l below (plist-get it :lines)
                                             collect (etaf-node
                                                      'box '(:height (lh 1))
                                                      (list (format "%s-%d"
                                                                    (plist-get it :title)
                                                                    l)))))))))
                              (let ((rt (etaf-runtime-for-buffer b)))
                                (etaf-scroll-to rt 'vla 25)
                                (etaf-runtime-flush rt)
                                (etaf-scroll-offset rt 'vla)))
                          (etaf-ui-reg--unmount-kill b)))))
            (let ((off-nil (scroll-after-measure nil))
                  (off-bot (scroll-after-measure 'bottom)))
              (should (= off-nil 25))
              (should (> off-bot off-nil)))))
      (etaf-ui-reg--unmount-kill buf))))

;;; 3. Sheet

(ert-deftest etaf-ui-reg-sheet-readonly-no-row-head-and-multiline-scroll ()
  "Sheet allows nil :on-commit, omits :row-head nil, and scrolls tall rows."
  (let* ((buf (generate-new-buffer " *etaf-ui-reg-sheet*"))
         (cursor (etaf-ref (cons 0 0)))
         (heights (make-hash-table :test 'eql)))
    (dotimes (r 25) (puthash r 2 heights)) ; 3 lines per row
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (etaf-ui-sheet
             :ref 'ro-sheet :rows 40 :columns 2 :widths (vector 8 8)
             :heights heights :height 6 :header t :row-head nil
             :cursor cursor :on-commit nil
             :cell-text (lambda (r c) (format "r%d.%d" r c)))))
          (let ((rt (etaf-runtime-for-buffer buf))
                (txt (etaf-ui-reg--buf-text buf)))
            (should (string-match-p "r0\\.0" txt))
            ;; First line of 3-line row 0 has NO underline; 3rd line has rule.
            (with-current-buffer buf
              (save-excursion
                (goto-char (point-min))
                (should (search-forward "r0.0" nil t))
                (let ((f0 (get-text-property (match-beginning 0) 'face)))
                  (should-not
                   (cl-some (lambda (s) (and (listp s) (plist-get s :underline)))
                            (if (keywordp (car-safe f0)) (list f0) f0))))))
            ;; Scroll 30 visual lines (row 10 starts at line 30).
            (etaf-ui-sheet-scroll rt 'ro-sheet 30)
            (etaf-runtime-flush rt)
            (should (string-match-p "r10\\.0" (etaf-ui-reg--buf-text buf)))
            ;; Row refs are NOT interned into global obarray.
            (should-not (intern-soft "ro-sheet-row-10"))))
      (etaf-ui-reg--unmount-kill buf))))

(etaf-define-component etaf-ui-reg--themed-sheet (&key cursor region)
  "Sheet wrapped in a custom Theme."
  :setup (etaf-theme-provide '(:ui-table-selected-bg "#113355"
                               :ui-table-selected-fg "#EEFFAA"))
  :render
  (etaf-view
   (etaf-ui-sheet :ref 'ts :rows 4 :columns 2 :widths (vector 6 6)
                  :height 4 :cursor cursor :region region
                  :on-commit nil
                  :cell-text (lambda (r c) (format "t%d.%d" r c)))))

(ert-deftest etaf-ui-reg-sheet-multiline-edit-cache-isolation-and-theme ()
  "Sheet preserves tall row lines during edit, isolates caches, uses theme."
  (let* ((buf1 (generate-new-buffer " *etaf-ui-reg-s1*"))
         (buf2 (generate-new-buffer " *etaf-ui-reg-s2*"))
         (buf3 (generate-new-buffer " *etaf-ui-reg-s3*"))
         (c1 (etaf-ref (cons 0 0)))
         (c2 (etaf-ref (cons 0 0)))
         (c3 (etaf-ref (cons 0 0)))
         (r3 (etaf-ref (cons 0 1)))
         (ed1 (etaf-ref nil))
         (h1 (make-hash-table :test 'eql)))
    (puthash 0 2 h1)
    (unwind-protect
        (progn
          ;; Two sheets sharing the same :ref in separate runtimes stay isolated.
          (etaf-mount
           buf1
           (etaf-view
            (etaf-ui-sheet :ref 'same-ref :rows 5 :columns 2 :widths (vector 6 6)
                           :heights h1 :height 6 :cursor c1 :editing ed1
                           :on-commit #'ignore
                           :cell-text (lambda (r c) (format "A%d.%d" r c)))))
          (etaf-mount
           buf2
           (etaf-view
            (etaf-ui-sheet :ref 'same-ref :rows 5 :columns 2 :widths (vector 6 6)
                           :height 4 :cursor c2 :on-commit nil
                           :cell-text (lambda (r c) (format "B%d.%d" r c)))))
          (should (string-match-p "A0\\.0" (etaf-ui-reg--buf-text buf1)))
          (should (string-match-p "B0\\.0" (etaf-ui-reg--buf-text buf2)))
          ;; Editing 3-line row 0 keeps 2 filler lines above row 1.
          (etaf-ui-sheet-begin-edit (etaf-runtime-for-buffer buf1)
                                    'same-ref ed1 (cons 0 0))
          (let* ((lines (split-string (etaf-ui-reg--buf-text buf1) "\n"))
                 (r0 (cl-position-if (lambda (l) (string-match-p "A0\\.1" l)) lines))
                 (r1 (cl-position-if (lambda (l) (string-match-p "A1\\.0" l)) lines)))
            (should r0)
            (should r1)
            (should (= (- r1 r0) 3)))
          (etaf-text-input-end 'cancel)
          ;; Injected theme supplies :ui-table-selected-bg.
          (etaf-mount buf3 (etaf-view (etaf-ui-reg--themed-sheet
                                       :cursor c3 :region r3)))
          (with-current-buffer buf3
            (save-excursion
              (goto-char (point-min))
              (should (search-forward "t0.1" nil t))
              (let ((f (get-text-property (match-beginning 0) 'face)))
                (should (cl-some (lambda (s)
                                   (equal "#113355" (and (listp s)
                                                         (plist-get s :background))))
                                 (if (keywordp (car-safe f)) (list f) f)))))))
      (etaf-ui-reg--unmount-kill buf1)
      (etaf-ui-reg--unmount-kill buf2)
      (etaf-ui-reg--unmount-kill buf3))))

;;; 4. Chart & Spinner reactive props

(ert-deftest etaf-ui-reg-chart-reactive-props-and-bar-hit-test ()
  "Chart updates reactively when props change and maps bar clicks accurately."
  (skip-unless (or (featurep 'egfx) (require 'egfx nil t)))
  (let ((buf (generate-new-buffer " *etaf-ui-reg-chart*"))
        (chart-type (etaf-ref 'line))
        (show-grid (etaf-ref t))
        (captured-cmds nil)
        (captured-click nil)
        (selected nil)
        (fake-canvas (list :fake-canvas t)))
    (unwind-protect
        (let ((noninteractive nil))
          (cl-letf (((symbol-function 'etaf-display-capabilities)
                     (lambda (&optional _f) '(:graphic t :svg t :gpu t)))
                    ((symbol-function 'egfx-available-p) (lambda (&rest _) t))
                    ((symbol-function 'egfx-live-p) (lambda (cv) (eq cv fake-canvas)))
                    ((symbol-function 'egfx-canvas)
                     (lambda (&rest args)
                       (setq captured-click (plist-get args :on-click))
                       fake-canvas))
                    ((symbol-function 'egfx-configure)
                     (lambda (_cv &rest args)
                       (when (plist-member args :on-click)
                         (setq captured-click (plist-get args :on-click)))))
                    ((symbol-function 'egfx-on-frame) #'ignore)
                    ((symbol-function 'egfx-refresh) #'ignore)
                    ((symbol-function 'egfx-close) #'ignore)
                    ((symbol-function 'egfx-draw)
                     (lambda (_cv cmds) (setq captured-cmds cmds))))
            (etaf-mount
             buf
             (lambda ()
               (etaf-view
                (etaf-ui-chart
                 :type (etaf-value chart-type)
                 :show-grid (etaf-value show-grid)
                 :series '(10 20 30) :labels '("A" "B" "C")
                 :columns 40 :rows 10
                 :on-select (lambda (info) (push (plist-get info :index) selected)))))
             '(:viewport-width 364 :viewport-height 16))
            (let ((rt (etaf-runtime-for-buffer buf)))
              (etaf-runtime-flush rt)
              (should (cl-some (lambda (c) (eq (car c) :polyline)) captured-cmds))
              ;; Switch dynamically from line -> bar and disable gridlines.
              (etaf-set-value chart-type 'bar)
              (etaf-set-value show-grid nil)
              (etaf-runtime-flush rt)
              (should (cl-some (lambda (c) (eq (car c) :box)) captured-cmds))
              (should-not (cl-some (lambda (c) (eq (car c) :polyline)) captured-cmds))
              (should-not (cl-some (lambda (c) (eq (car c) :line)) captured-cmds))
              ;; Read live plot bounds from the :clip draw command.
              ;; 3 bars: 28% across plot is inside bar 0 (line rounding would hit 1),
              ;; 72% across plot is inside bar 2 (line rounding would hit 1).
              (let* ((clip (cl-find-if
                            (lambda (c) (and (eq (car c) :clip) (plist-get (cdr c) :at)))
                            captured-cmds))
                     (pad-l (car (plist-get (cdr clip) :at)))
                     (pw (car (plist-get (cdr clip) :size))))
                (should (and pad-l pw (> pw 0)))
                (should (functionp captured-click))
                (funcall captured-click (list :x (+ pad-l (* 0.28 pw)) :y 50.0))
                (funcall captured-click (list :x (+ pad-l (* 0.72 pw)) :y 50.0))
                (should (equal (nreverse selected) '(0 2)))))))
      (etaf-ui-reg--unmount-kill buf))))

(ert-deftest etaf-ui-reg-spinner-reactive-style-and-interval ()
  "Spinner updates glyph style and frame interval when props change."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-spinner*"))
        (style (etaf-ref 'line))
        (interval (etaf-ref 0.2)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (lambda ()
             (etaf-view
              (etaf-ui-spinner :style (etaf-value style)
                               :interval (etaf-value interval)
                               :label "Work")))
           '(:viewport-width 320 :viewport-height 6))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (should (string-match-p "[|/\\\\-]" (etaf-ui-reg--buf-text buf)))
            (etaf-set-value style 'dots)
            (etaf-set-value interval 0.02)
            (etaf-runtime-flush rt)
            (should (string-match-p "·" (etaf-ui-reg--buf-text buf)))
            (let ((before (etaf-ui-reg--buf-text buf))
                  (deadline (+ (float-time) 1.5)))
              (while (and (equal before (etaf-ui-reg--buf-text buf))
                          (< (float-time) deadline))
                (accept-process-output nil 0.01))
              (should-not (equal before (etaf-ui-reg--buf-text buf))))))
      (etaf-ui-reg--unmount-kill buf))))

;;; 5. Range

(ert-deftest etaf-ui-reg-range-click-clears-drag-and-small-int-step ()
  "Range clears drag on click, steps small integer spans by 1, caches SVG."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-range*"))
        (val (etaf-ref 2))
        (reported nil))
    (unwind-protect
        (save-window-excursion
          (delete-other-windows)
          (set-window-buffer (selected-window) buf)
          (etaf-mount
           buf
           (lambda ()
             (etaf-view
              (flex :flex-direction 'column :width '(vw 100) :height '(vh 100)
                (etaf-ui-range :value val :min 0 :max 5
                               :ref 'r-track :fill-ref 'r-fill
                               :on-commit (lambda (v) (push v reported))))))
           '(:viewport-width 200 :viewport-height 6))
          (let ((rt (etaf-runtime-for-buffer buf)))
            ;; Small integer range 0..5 steps by at least 1 on Right/Left.
            (etaf-focus rt 'r-track)
            (etaf-direction 'right rt)
            (etaf-direction 'left rt)
            (should (equal (nreverse reported) '(3 1)))
            ;; Clicking without mutating controlled :value does not freeze fill.
            (let ((before-w (plist-get (etaf-runtime-host-props-for rt 'r-fill) :width)))
              (etaf-dispatch-event
               rt 'r-track 'press
               (list :host-ref 'r-track :window (selected-window)
                     :buffer buf :position (cons 190 0))
               t)
              (etaf-runtime-flush rt)
              (should (equal before-w
                             (plist-get (etaf-runtime-host-props-for rt 'r-fill)
                                        :width))))))
      (etaf-ui-reg--unmount-kill buf))))

;;; 6. Floating surfaces

(ert-deftest etaf-ui-reg-surface-empty-modal-side-zindex-and-validation ()
  "Empty modals focus panel/Escape, dialog forwards :side, z-index stacks."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-surf*"))
        (open1 (etaf-ref nil))
        (open2 (etaf-ref nil)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 80) :height '(lh 24)
              (etaf-ui-button :ref 'opener :label "Open"
                              :on-press (lambda () (setf (etaf-value open1) t)))
              (etaf-ui-dialog :open open1 :title "Empty Modal" :close-label nil
                              :placement 'right
                              :on-close (lambda () (setf (etaf-value open1) nil))
                (etaf-ui-label :text "Read only notice")
                (etaf-ui-dialog :open open2 :title "Inner"
                                :on-close (lambda () (setf (etaf-value open2) nil))
                  (etaf-ui-label :text "Nested"))))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (etaf-focus rt 'opener)
            (etaf-activate rt)
            (should (etaf-value open1))
            ;; Right-placed dialog forwards :side -> full viewport height.
            (let* ((panel (etaf-ui-reg--find-host-by-class rt "etaf-floating-panel"))
                   (h (plist-get (cdr panel) :height)))
              (should (or (equal h '(% 100))
                          (and (consp h) (eq (car h) 'lh) (>= (cadr h) 20)))))
            ;; Empty modal focuses its panel so Escape closes it!
            (with-current-buffer buf
              (let ((cmd (key-binding (kbd "<escape>"))))
                (should (commandp cmd))
                (call-interactively cmd)))
            (should-not (etaf-value open1))
            (should (eq (etaf-focused-host-ref rt) 'opener))
            ;; Nested modals get monotonically increasing z-index.
            (etaf-set-value open1 t)
            (etaf-set-value open2 t)
            (let ((panel-zs
                   (cl-loop for e in (etaf-runtime-host-props-entries rt)
                            when (equal "etaf-floating-panel"
                                        (plist-get (cdr e) :class))
                            collect (plist-get (cdr e) :z-index))))
              (should (= (length panel-zs) 2))
              (should (/= (nth 0 panel-zs) (nth 1 panel-zs))))))
      (etaf-ui-reg--unmount-kill buf)))
  ;; Tooltip and Toast validate :anchor and :variant consistently.
  (dolist (bad (list (etaf-node 'etaf-ui-tooltip
                                (list :open nil :anchor "" :text "Tip"
                                      :on-close #'ignore)
                                nil)
                     (etaf-node 'etaf-ui-toast
                                (list :open nil :anchor 42 :message "Hi"
                                      :on-close #'ignore)
                                nil)
                     (etaf-node 'etaf-ui-toast
                                (list :open nil :anchor "ok" :message "Hi"
                                      :variant 'bogus :on-close #'ignore)
                                nil)))
    (with-temp-buffer
      (should-error (etaf-mount (current-buffer) bad)
                    :type 'etaf-component-call-error))))

(ert-deftest etaf-ui-reg-dropdown-does-not-intern-item-refs ()
  "Dropdown menu item refs use uninterned symbols rather than global obarray."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-dd*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 60) :height '(lh 16)
              (etaf-ui-dropdown-menu
               :label "Menu"
               :items '((:key unique-reg-key-987 :label "Action"))
               :on-select #'ignore))))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (trigger (etaf-ui-reg--find-host-by-label rt "Menu")))
            (etaf-focus rt trigger)
            (etaf-activate rt)
            (let ((item-ref (etaf-ui-reg--find-host-by-label rt "Action")))
              (should item-ref)
              (should (symbolp item-ref))
              (should-not (intern-soft (symbol-name item-ref))))))
      (etaf-ui-reg--unmount-kill buf))))

;;; 7. Medium fixes

(ert-deftest etaf-ui-reg-number-input-nil-bounds-and-calendar-dates ()
  "NumberInput steps cleanly from nil when 0 is out of bounds; dates validate."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-num*"))
        (pos-val (etaf-ref nil))
        (neg-val (etaf-ref nil)))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 60)
              (etaf-ui-number-input :bind pos-val :label "Pos" :min 10 :max 20)
              (etaf-ui-number-input :bind neg-val :label "Neg" :min -20 :max -10))))
          (let ((rt (etaf-runtime-for-buffer buf)))
            (etaf-dispatch-event rt (etaf-ui-reg--find-host-by-label rt "Increase Pos") 'press)
            (should (= (etaf-value pos-val) 10))
            (etaf-dispatch-event rt (etaf-ui-reg--find-host-by-label rt "Decrease Neg") 'press)
            (should (= (etaf-value neg-val) -10))))
      (etaf-ui-reg--unmount-kill buf)))
  ;; DatePicker rejects impossible calendar dates and accepts real leap days.
  (dolist (bad '("2026-99-99" "2026-02-31" "2026-02-29" "1900-02-29" "2026-04-31"))
    (with-temp-buffer
      (should-error
       (etaf-mount (current-buffer)
                   (etaf-view (etaf-ui-date-picker :value bad)))
       :type 'etaf-component-call-error)))
  (with-temp-buffer
    (unwind-protect
        (progn
          (etaf-mount (current-buffer)
                      (etaf-view (etaf-ui-date-picker :value "2024-02-29")))
          (should (string-match-p "2024-02-29" (buffer-string))))
      (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
        (etaf-unmount rt)))))

(ert-deftest etaf-ui-reg-pane-resizer-direction-and-statistic-reactive-trend ()
  "Pane resizer handles :on-direction on both sides; Statistic accepts ref trend."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-res-stat*"))
        (size (etaf-ref 200))
        (trend (etaf-ref "+5%")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 60)
              (row :height '(lh 1)
                (box :width '(px 100) "Left")
                (etaf-ui-pane-resizer :ref 'res-left :size size :side 'left
                                      :min 150 :max 250
                                      :on-change (lambda (w) (etaf-set-value size w))))
              (etaf-ui-statistic :label "Users" :value 42 :trend trend)))
           '(:viewport-width 480 :viewport-height 12))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (props (etaf-runtime-host-props-for rt 'res-left)))
            (should (functionp (plist-get props :on-direction)))
            ;; On :side 'left, pressing Left widens the pane on the right.
            (etaf-focus rt 'res-left)
            (etaf-direction 'left rt)
            (should (> (etaf-value size) 200))
            (should (string-match-p "\\+5%" (etaf-ui-reg--buf-text buf)))
            (etaf-set-value trend "+12%")
            (should (string-match-p "\\+12%" (etaf-ui-reg--buf-text buf)))))
      (etaf-ui-reg--unmount-kill buf))))

(etaf-define-component etaf-ui-reg--themed-avatar (&key background src)
  "Circle avatar rendered under an injected Theme."
  :setup (etaf-theme-provide '(:ui-info-bg "#112233" :ui-info-fg "#AABBCC"))
  :render
  (etaf-view (etaf-ui-avatar :name "Ada" :shape 'circle
                             :background background :src src)))

(defun etaf-ui-reg--find-svg-data (buf)
  "Scan BUF for the first SVG image `:data' string in a `display' property."
  (with-current-buffer buf
    (let ((pos (point-min))
          (end (point-max))
          (found nil))
      (while (and (null found) (< pos end))
        (let* ((disp (get-text-property pos 'display))
               (img (cond ((eq (car-safe disp) 'image) disp)
                          ((consp (car-safe disp)) (assq 'image disp)))))
          (when (and img (eq (plist-get (cdr img) :type) 'svg))
            (setq found (plist-get (cdr img) :data))))
        (setq pos (next-single-property-change pos 'display nil end)))
      found)))

(ert-deftest etaf-ui-reg-avatar-theme-escape-and-search-field-validation ()
  "Avatar uses injected theme and escapes SVG; SearchField validates callbacks."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-avatar*")))
    (unwind-protect
        (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                  ((symbol-function 'display-images-p) (lambda (&optional _) t))
                  ((symbol-function 'image-type-available-p)
                   (lambda (type) (eq type 'svg)))
                  ((symbol-function 'image-type)
                   (lambda (_data &optional type _data-p) (or type 'svg)))
                  ((symbol-function 'image-size)
                   (lambda (spec &rest _)
                     (cons (or (plist-get (cdr spec) :width) 1)
                           (or (plist-get (cdr spec) :height) 1)))))
          (let ((svg1 nil) (svg2 nil) (svg3 nil))
            (etaf-mount buf (etaf-view (etaf-ui-reg--themed-avatar)))
            (setq svg1 (etaf-ui-reg--find-svg-data buf))
            (should (stringp svg1))
            (should (string-match-p "#112233" svg1))
            (should (string-match-p "#AABBCC" svg1))
            (etaf-unmount (etaf-runtime-for-buffer buf))
            (etaf-mount buf (etaf-view (etaf-ui-reg--themed-avatar
                                        :background "'><script/>")))
            (setq svg2 (etaf-ui-reg--find-svg-data buf))
            (should (stringp svg2))
            (should-not (string-match-p "<script" svg2))
            (etaf-unmount (etaf-runtime-for-buffer buf))
            ;; Oversized photo payload (> 5 MiB) is skipped, falling back to initials.
            (let ((huge (list 'image :type 'png
                              :data (make-string (+ (* 5 1024 1024) 8) ?a))))
              (etaf-mount buf (etaf-view (etaf-ui-reg--themed-avatar :src huge)))
              (setq svg3 (etaf-ui-reg--find-svg-data buf))
              (should (stringp svg3))
              (should (string-match-p ">AD<" svg3))
              (should-not (string-match-p "data:image/png;base64," svg3)))))
      (etaf-ui-reg--unmount-kill buf)))
  ;; SearchField rejects non-function callbacks and non-string :value.
  (dolist (props '((:on-focus 42) (:on-submit 42) (:on-cancel 42) (:value 123)))
    (with-temp-buffer
      (should-error
       (etaf-mount (current-buffer)
                   (etaf-node 'etaf-ui-search-field props nil))
       :type 'etaf-component-call-error))))

(ert-deftest etaf-ui-reg-readonly-table-list-tree-and-aria ()
  "Read-only table keeps ref/selected; read-only list/tree avoid dead stops."
  (let ((buf (generate-new-buffer " *etaf-ui-reg-ro*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 60)
              (etaf-ui-table
               :columns '((:key :name :label "Name" :width 10))
               :rows '((:id 1 :name "Ada") (:id 2 :name "Lin"))
               :row-key (lambda (r) (plist-get r :id))
               :row-ref (lambda (r) (intern (format "reg-tbl-row-%d"
                                                    (plist-get r :id))))
               :row-selected-p (lambda (r) (= (plist-get r :id) 1)))
              (etaf-ui-list :items '((:key a :title "One") (:key b :title "Two")))
              (etaf-ui-tree :items '((:key r :label "Root"
                                      :children ((:key c :label "Child"))))
                            :expanded '(r)))))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (r1 (etaf-runtime-host-props-for rt 'reg-tbl-row-1))
                 (r2 (etaf-runtime-host-props-for rt 'reg-tbl-row-2))
                 (tab-stops
                  (cl-loop for e in (etaf-runtime-host-props-entries rt)
                           for ti = (plist-get (cdr e) :tab-index)
                           when (and (integerp ti) (>= ti 0))
                           collect e)))
            ;; Read-only table keeps :row-ref and :aria-selected without tab stop.
            (should r1)
            (should r2)
            (should (eq t (plist-get r1 :aria-selected)))
            (should-not (plist-get r2 :aria-selected))
            ;; Zero focusable tab stops across read-only table, list and tree!
            (should (null tab-stops)))
          ;; Interactive tree uses :aria-expanded, not :aria-selected.
          (etaf-unmount (etaf-runtime-for-buffer buf))
          (etaf-mount
           buf
           (etaf-view
            (etaf-ui-tree
             :items '((:key open-b :label "OpenBranch"
                       :children ((:key leaf :label "Leaf")))
                      (:key closed-b :label "ClosedBranch"
                       :children ((:key leaf2 :label "Leaf2"))))
             :expanded '(open-b)
             :on-toggle #'ignore :on-select #'ignore)))
          (let* ((rt (etaf-runtime-for-buffer buf))
                 (open-ref (etaf-ui-reg--find-host-by-label rt "OpenBranch"))
                 (closed-ref (etaf-ui-reg--find-host-by-label rt "ClosedBranch"))
                 (open-p (etaf-runtime-host-props-for rt open-ref))
                 (closed-p (etaf-runtime-host-props-for rt closed-ref)))
            (should (eq t (plist-get open-p :aria-expanded)))
            (should-not (plist-get open-p :aria-selected))
            (should (eq 'false (plist-get closed-p :aria-expanded)))))
      (etaf-ui-reg--unmount-kill buf))))

(ert-deftest etaf-ui-reg-braille-chart-and-custom-svg-icon-fallback ()
  "Braille chart validates/clamps bounds; custom SVG icons use terminal set."
  (with-temp-buffer
    (should-error
     (etaf-mount (current-buffer)
                 (etaf-view (etaf-ui-braille-chart :values '(1 2 3)
                                                   :min 10 :max 5)))
     :type 'etaf-component-call-error))
  (let ((buf (generate-new-buffer " *etaf-ui-reg-braille*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view (etaf-ui-braille-chart :values '(-50 50 200)
                                             :min 0 :max 100
                                             :width 10 :height 4)))
          (let ((txt (replace-regexp-in-string "\n" "" (etaf-ui-reg--buf-text buf))))
            (should (> (length txt) 0))
            (should (cl-every (lambda (ch) (<= #x2800 ch #x28ff))
                              (string-to-list txt)))))
      (etaf-ui-reg--unmount-kill buf)))
  ;; Custom SVG-kind icon set falls back to terminal icon set on text displays.
  (unwind-protect
      (progn
        (etaf-ui-icon-set-register
         'reg-custom-svg
         '(:kind svg :viewbox [0 0 14 14]
           :paths ((play . "<path/>") (only-custom . "<path/>"))
           :fallback ((play . "CUSTOM") (only-custom . "OC"))))
        (let ((etaf-ui-terminal-icon-set 'tty))
          (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) nil))
                    ((symbol-function 'image-type-available-p) (lambda (_) nil)))
            (should (equal "▶" (substring-no-properties
                                (car (etaf-ui-icon-lines 'play
                                                         :set 'reg-custom-svg)))))
            (should (equal "OC" (substring-no-properties
                                 (car (etaf-ui-icon-lines 'only-custom
                                                          :set 'reg-custom-svg))))))))
    (etaf-ui-icon-set-remove 'reg-custom-svg)))

(provide 'etaf-ui-regression-tests)
;;; etaf-ui-regression-tests.el ends here
