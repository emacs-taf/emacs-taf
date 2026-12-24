;;; etaf-ui-controls-tests.el --- Public catalog controls, affordance, label and reactions -*- lexical-binding: t; -*-

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'etaf-ui)
(require 'ebox)

(defun etaf-ui-modern-test-activate (runtime label)
  "Activate the visible LABEL through RUNTIME's public target interface."
  (let ((target
         (car (cl-find-if
               (lambda (entry)
                 (and (equal label (plist-get (cdr entry) :aria-label))
                      (etaf-host-ref-position runtime (car entry))))
               (etaf-runtime-host-props-entries runtime)))))
    (should target)
    (etaf-focus runtime target)
    (etaf-activate runtime)))

(ert-deftest etaf-ui-feedback-and-navigation-render-public-contracts ()
  "Feedback and navigation Components render and dispatch through public refs."
  (with-temp-buffer
    (let ((active (etaf-ref 'one))
          (open (etaf-ref nil))
          (selected nil))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 25)
                (etaf-ui-alert :title "Notice" :message "Ready" :variant 'info)
                (etaf-ui-tabs :items '((:key one :label "One" :count 17)
                                    (:key two :label "Two"))
                           :active active
                           :on-change (lambda (key) (setf selected key (etaf-value active) key)))
                (etaf-ui-accordion
                 :items '((:key details :label "Details" :content "More"))
                 :open open :multiple nil
                 :on-toggle (lambda (keys) (setf (etaf-value open) keys)))
                (etaf-ui-badge :text "Ready" :variant 'success)
                (etaf-ui-breadcrumb :items '("Home" "Collection" "Item")
                                 :on-select (lambda (index) (setq selected index)))
                (etaf-ui-progress :value 3 :max 4 :label "Progress"))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (should (string-match-p "Notice" (buffer-string)))
              (should (etaf-runtime-mounted-p runtime))
              (should (string-match-p "Progress" (buffer-string)))
              (should (string-match-p "17" (buffer-string)))
              (etaf-ui-modern-test-activate runtime "Two")
              (should (eq selected 'two))
              (should (eq (etaf-value active) 'two))
              (etaf-ui-modern-test-activate runtime "Details")
              (should (equal (etaf-value open) '(details)))
              (should (string-match-p "More" (buffer-string)))
              (etaf-ui-modern-test-activate runtime "Home")
              (should (equal selected 0))
              (etaf-ui-modern-test-activate runtime "Collection")
              (should (equal selected 1))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-tabs-address-items-by-ref ()
  "A tab item's optional :ref reaches the rendered control."
  (with-temp-buffer
    (let ((active (etaf-ref 'one))
          (selected nil))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 40)
                (etaf-ui-tabs :items '((:key one :label "One" :ref one-tab)
                                    (:key two :label "Two" :ref two-tab))
                           :active active
                           :on-change (lambda (key)
                                        (setf selected key
                                              (etaf-value active) key))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (should (etaf-host-ref-position runtime 'two-tab))
              (etaf-dispatch-event runtime 'two-tab 'press)
              (should (eq selected 'two))
              (should (eq (etaf-value active) 'two))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-tabs-keep-every-label-in-place-when-switching ()
  "Switching the active tab never moves any tab label."
  (with-temp-buffer
    (let ((active (etaf-ref 'one)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 60)
                (etaf-ui-tabs :items '((:key one :label "One" :count 3)
                                    (:key two :label "Two")
                                    (:key three :label "Three"))
                           :active active
                           :on-change (lambda (key) (setf (etaf-value active) key))))))
            (cl-flet ((columns ()
                        (mapcar (lambda (label)
                                  (save-excursion
                                    (goto-char (point-min))
                                    (search-forward label)
                                    (- (current-column) (length label))))
                                '("One" "Two" "Three"))))
              (let ((before (columns)))
                (setf (etaf-value active) 'three)
                (should (equal (columns) before))
                (setf (etaf-value active) 'two)
                (should (equal (columns) before)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(defun etaf-ui-modern-test-label-layout (runtime labels)
  "Return LABELS' painted positions, sizes and font weights in RUNTIME."
  (mapcar
   (lambda (label)
     (let* ((entry (cl-find-if
                    (lambda (entry) (equal label (plist-get (cdr entry) :aria-label)))
                    (etaf-runtime-host-props-entries runtime)))
            (size (etaf-host-ref-size runtime (car entry))))
       (save-excursion
         (goto-char (point-min))
         (search-forward label)
         (list (- (current-column) (string-width label)) size
               (plist-get (cdr entry) :font-weight)))))
   labels))

(ert-deftest etaf-ui-selection-keeps-label-positions-sizes-and-typeface ()
  "Choice controls change selection paint, never label geometry."
  (dolist (component '(etaf-ui-tabs etaf-ui-segmented etaf-ui-steps etaf-ui-select))
    (with-temp-buffer
      (let* ((value (etaf-ref 'one))
             (change (lambda (next) (etaf-set-value value next)))
             (items '((:key one :label "One") (:key two :label "Two")
                      (:key three :label "Three")))
             (props (pcase component
                      ('etaf-ui-tabs (list :items items :active value :on-change change))
                      ('etaf-ui-steps (list :items items :current value :on-change change))
                      (_ (list :options '((one . "One") (two . "Two") (three . "Three"))
                               :bind value))))
             (runtime (progn
                        (etaf-mount (current-buffer) (etaf-node component props nil))
                        (etaf-runtime-for-buffer (current-buffer)))))
        (unwind-protect
            (let ((before (etaf-ui-modern-test-label-layout runtime '("One" "Two" "Three"))))
              (dolist (label '("Three" "Two" "One"))
                (etaf-ui-modern-test-activate runtime label)
                (let ((after (etaf-ui-modern-test-label-layout runtime '("One" "Two" "Three"))))
                  (ert-info ((format "%s selecting %s" component label))
                    (should (equal before after))))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-disclosures-use-arrows-and-stable-control-names ()
  "Disclosure arrows are visual cues, never letters in accessible control names."
  (with-temp-buffer
    (let ((open (etaf-ref nil)) (expanded (etaf-ref nil)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 30)
                (etaf-ui-menu :label "Operations" :items '((:key copy :label "Copy"))
                           :on-select #'ignore)
                (etaf-ui-select :label "Choice" :placeholder "Choose" :options '((a . "Alpha"))
                             :presentation 'dropdown :on-change #'ignore)
                (etaf-ui-dropdown-menu :label "Actions" :items '((:key copy :label "Copy"))
                                    :on-select #'ignore)
                (etaf-ui-accordion :items '((:key details :label "Details" :content "Body"))
                                :open open :on-toggle (lambda (keys) (etaf-set-value open keys)))
                (etaf-ui-tree :items '((:key branch :label "Branch"
                                    :children ((:key leaf :label "Leaf"))))
                           :expanded expanded
                           :on-toggle (lambda (keys) (etaf-set-value expanded keys))))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (text (buffer-substring-no-properties (point-min) (point-max))))
              (dolist (caption '("Operations ⌄" "Choose ⌄" "Actions ⌄" "› Details" "› Branch"))
                (should (string-match-p (regexp-quote caption) text)))
              (etaf-ui-modern-test-activate runtime "Details")
              (let ((before (etaf-ui-modern-test-label-layout runtime '("Branch"))))
                (etaf-ui-modern-test-activate runtime "Branch")
                (let ((after (etaf-ui-modern-test-label-layout runtime '("Branch"))))
                  (should (equal before after))))
              (setq text (buffer-substring-no-properties (point-min) (point-max)))
              (should (string-match-p "⌄ Details" text))
              (should (string-match-p "⌄ Branch" text))
              (should (string-match-p "Body" text))
              (should (string-match-p "Leaf" text))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-calendar-aligns-weekdays-dates-and-selection ()
  "Every date stays under its weekday, including leading blanks and selection."
  (with-temp-buffer
    (let ((day (etaf-ref 14)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (etaf-ui-calendar :month '(2026 10) :value (etaf-value day)
                             :on-change (lambda (date) (etaf-set-value day (nth 2 date))))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (weekdays
                    (mapcar (lambda (label)
                              (save-excursion
                                (goto-char (point-min)) (search-forward label)
                                (etaf-string-pixel-width
                                 (buffer-substring (line-beginning-position) (- (point) 2)))))
                            '("Mo" "Tu" "We" "Th" "Fr" "Sa" "Su"))))
              (dolist (selected '(1 16 31))
                (etaf-ui-modern-test-activate runtime (format "October %d" selected))
                (should (= (etaf-value day) selected))
                (dotimes (index 31)
                  (let* ((date (1+ index))
                         (entry (cl-find-if
                                 (lambda (entry)
                                   (equal (format "October %d" date)
                                          (plist-get (cdr entry) :aria-label)))
                                 (etaf-runtime-host-props-entries runtime)))
                         (bounds (etaf-host-ref-bounds runtime (car entry)))
                         (column (save-excursion
                                   (goto-char (car bounds))
                                   (search-forward (format "%2d" date) (cdr bounds))
                                   (etaf-string-pixel-width
                                    (buffer-substring (line-beginning-position) (- (point) 2))))))
                    (ert-info ((format "Day %d with %d selected" date selected))
                      (should (= column (nth (% (+ index 3) 7) weekdays)))))))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-selection-components-render-public-contracts ()
  "Selection Components render controlled values through the public DSL."
  (with-temp-buffer
    (let ((choice (etaf-ref 'cozy))
          (kind (etaf-ref 'brand))
          (enabled (etaf-ref t))
          (zoom (etaf-ref 80))
          (name (etaf-ref "Atelier"))
          (launch-date (etaf-ref "2026-09-16")))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 25)
                (etaf-ui-radio :bind choice :label "Density"
                            :options '((compact . "Compact") (cozy . "Cozy")))
                (etaf-ui-segmented :bind kind
                                :options '((brand . "Brand") (product . "Product")))
                (etaf-ui-switch :bind enabled :label "Live updates")
                (etaf-ui-slider :bind zoom :label "Zoom" :min 40 :max 120 :step 10)
                (etaf-text-input :bind name :label "Name")
                (etaf-ui-date-picker :bind launch-date :label "Launch date"))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (should (etaf-runtime-mounted-p runtime))
              (should (string-match-p "Density" (buffer-string)))
              (should (string-match-p "Live updates" (buffer-string)))
              (should (string-match-p "80" (buffer-string)))
              (should (string-match-p "Launch date" (buffer-string)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-slider-arrows-stay-on-aligned-values ()
  "Bound sliders keep every arrow result aligned, including non-step maxima."
  (dolist (case '((0 5 2 4 ((right . 4) (left . 2) (left . 0) (left . 0)
                            (right . 2) (right . 4) (right . 4)))
                  (-5 2 3 1 ((right . 1) (left . -2) (left . -5) (left . -5)))
                  (3 4 5 3 ((right . 3) (left . 3)))
                  (7 7 2 7 ((right . 7) (left . 7)))
                  (0 6 2 4 ((right . 6) (right . 6) (left . 4)))))
    (pcase-let ((`(,low ,high ,step ,initial ,moves) case))
      (with-temp-buffer
        (let ((value (etaf-ref initial)))
          (unwind-protect
              (progn
                (etaf-mount
                 (current-buffer)
                 (etaf-view
                  (etaf-ui-slider :bind value :min low :max high :step step
                               :label "Aligned value")))
                (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                       (target (car (cl-find-if
                                     (lambda (entry)
                                       (equal "Aligned value"
                                              (plist-get (cdr entry) :aria-label)))
                                     (etaf-runtime-host-props-entries runtime)))))
                  (should target)
                  (etaf-focus runtime target)
                  (dolist (move moves)
                    (etaf-direction (car move) runtime)
                    (ert-info ((format "%s..%s step %s, %s" low high step (car move)))
                      (should (= (etaf-value value) (cdr move)))
                      (let* ((bounds (etaf-host-ref-bounds runtime target))
                             (text (buffer-substring-no-properties (car bounds) (cdr bounds))))
                        (should (string-match-p (format "◀  %d  ▶" (cdr move)) text)))))))
            (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-unmount runtime))))))))

(ert-deftest etaf-ui-keycap-and-check-mark-render-public-contracts ()
  "Keycaps keep both levels and dispatch; check marks draw all four states."
  (with-temp-buffer
    (let ((pressed nil))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              ;; One control per row: a batch canvas is narrow at one cell per
              ;; column, so a caption only survives in its own row.
              (column :width '(ch 30)
                (etaf-ui-keycap :text "x" :label "Done" :aria-label "Done"
                             :on-press (lambda () (setq pressed 'action)))
                (etaf-ui-keycap :text "B" :level 'region :label "Tasks" :active t)
                (etaf-ui-keycap :text "m" :label "Move" :disabled t)
                (etaf-ui-keycap :text "Esc" :label "Close")
                (etaf-ui-check-mark :state 'empty)
                (etaf-ui-check-mark :state 'done)
                (etaf-ui-check-mark :state 'dropped)
                (etaf-ui-check-mark :state 'skipped)
                (etaf-ui-check-mark :state 'done :glyph "OK"))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer)))
                  (text (buffer-substring-no-properties (point-min) (point-max))))
              (should (etaf-runtime-mounted-p runtime))
              ;; Captions are drawn beside the cap, not inside it.
              (should (string-match-p "x" text))
              (should (string-match-p "Done" text))
              (should (string-match-p "Tasks" text))
              (should (string-match-p "Move" text))
              ;; A text frame spells each mark with its own word.
              (should (string-match-p "待" text))
              (should (string-match-p "完" text))
              (should (string-match-p "弃" text))
              (should (string-match-p "跳" text))
              ;; An explicit glyph replaces the default spelling.
              (should (string-match-p "OK" text))
              (should-error (etaf-render (etaf-view (etaf-ui-keycap :text ""))))
              (should-error (etaf-render (etaf-view (etaf-ui-keycap :text "x" :level 'huge))))
              (should-error (etaf-render (etaf-view (etaf-ui-check-mark :state 'maybe))))
              (etaf-ui-modern-test-activate runtime "Done")
              (should (eq pressed 'action))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-composition-components-render-public-contracts ()
  "Tag, Kbd, Steps and List compose with caller-owned selection callbacks."
  (with-temp-buffer
    (let ((current (etaf-ref 'one)) (selected nil) (closed nil))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 25)
                (etaf-ui-tag :text "Ready" :variant 'success :closable t
                          :on-close (lambda () (setq closed t)))
                (etaf-ui-kbd :keys '("Ctrl" "K"))
                (row :item-gap '(ch 1)
                  (etaf-ui-avatar :name "Mina")
                  (etaf-ui-avatar :name "")
                  (etaf-ui-avatar :name "Ada" :initials "AL" :size '(ch 4)
                               :lines 2 :background "#2563eb")
                  (etaf-ui-avatar :name "Zed" :src "/nonexistent/photo.png"))
                (etaf-ui-steps
                 :current current
                 :items '((:key one :label "Plan") (:key two :label "Build"))
                 :on-change (lambda (key) (setf (etaf-value current) key)))
                (etaf-ui-list
                 :items '((:key one :title "Overview" :description "Start here")
                          (:key two :title "Details" :description "Keep composing"))
                 :on-select (lambda (key) (setf selected key))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (should (etaf-runtime-mounted-p runtime))
              (should (string-match-p "Ready" (buffer-string)))
              (should (string-match-p "Ctrl" (buffer-string)))
              (should (string-match-p "MI" (buffer-string)))
              (should (string-match-p (regexp-quote "?") (buffer-string)))
              ;; Text frames fall back to initials even with a photo source.
              (should (string-match-p "ZE" (buffer-string)))
              (should-error (etaf-render (etaf-view (etaf-ui-avatar :name "x" :shape 'star))))
              (let ((start (string-match "AL" (buffer-string))))
                (should start)
                (should (member '(:background "#2563eb")
                                (get-text-property (1+ start) 'face))))
              (should (string-match-p "Build" (buffer-string)))
              (should (string-match-p "1  Plan" (buffer-string)))
              (should (string-match-p "2  Build" (buffer-string)))
              (should (string-match-p "Keep composing" (buffer-string)))
              (etaf-ui-modern-test-activate runtime "Build")
              (should (eq (etaf-value current) 'two))
              (etaf-ui-modern-test-activate runtime "Details")
              (should (eq selected 'two))
              (etaf-ui-modern-test-activate runtime "Remove Ready")
              (should closed)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-list-draws-checkbox-selection-and-meta ()
  "A list draws the checkbox column, the trailing meta and the selected row."
  (with-temp-buffer
    (let ((selected nil))
      (etaf-mount
       (current-buffer)
       (etaf-view
        (etaf-ui-list
         :checkbox t
         :selected 'b
         :items '((:key a :title "Alpha" :meta "09:00" :checked nil)
                  (:key b :title "Beta" :meta "10:00" :checked t))
         :on-select (lambda (key) (setq selected key))))
       nil)
      (let ((text (buffer-substring-no-properties (point-min) (point-max))))
        (should (string-match-p "\\[ \\] +Alpha" text))
        (should (string-match-p "\\[x\\] +Beta" text))
        (should (string-match-p (regexp-quote "10:00") text)))
      (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
             (start (string-match "Beta" (buffer-substring-no-properties
                                          (point-min) (point-max)))))
        (should start)
        (should (get-text-property (1+ start) 'face))
        (etaf-ui-modern-test-activate runtime "Alpha")
        (should (eq selected 'a)))
      (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
        (etaf-unmount runtime)))))

(ert-deftest etaf-ui-composition-components-reject-invalid-props ()
  "Invalid shortcut keys, duplicate list identities and absent steps are rejected."
  (dolist (view '((etaf-ui-kbd :keys ("Ctrl" 2))
                  (etaf-ui-list :items ((:key same :title "First")
                                     (:key same :title "Second")))
                  (etaf-ui-tabs :items ((:key one :label "One" :count (1 2)))
                             :active one :on-change ignore)
                  (etaf-ui-steps :items ((:key one :label "Plan")) :current missing)))
    (with-temp-buffer
      (should-error (etaf-mount (current-buffer) (etaf-node (car view) (cdr view) nil))
                    :type 'etaf-view-error))))

(etaf-define-component etaf-ui-modern-test--themed-accordion (&key tokens open items multiple)
  "Accordion mounted under TOKENS so theme-derived hover and borders are testable."
  :setup (etaf-theme-provide tokens)
  :render
  (etaf-view
   (column :width '(ch 50)
     (etaf-ui-accordion :items items :open open :multiple multiple
                     :on-toggle (lambda (keys) (etaf-set-value open keys))))))

(ert-deftest etaf-ui-accordion-compact-borders-visible-hover-and-empty-body ()
  "Accordion headers stay compact, keep border paint on hover and skip empty bodies."
  (dolist (spec `((light . ,(etaf-theme-tokens
                             '(:bg "#ffffff" :fg "#1f2328" :panel "#f6f8fa"
                               :track "#e6ebf1" :border "#d1d9e0" :muted "#59636e")))
                  (dark . ,(etaf-theme-tokens
                            '(:bg "#191a1c" :fg "#e6edf3" :panel "#212328"
                              :track "#282b31" :border "#303338" :muted "#9198a1")))))
    (let* ((tokens (cdr spec))
           (open (etaf-ref nil))
           (items '((:key first :label "First Section" :content "Body line")
                    (:key empty :label "Empty Section" :content ""))))
      (with-temp-buffer
        (unwind-protect
            (progn
              (etaf-mount
               (current-buffer)
               (etaf-view
                (etaf-ui-modern-test--themed-accordion
                 :tokens tokens :open open :items items :multiple t)))
              (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                     (plain (buffer-substring-no-properties (point-min) (point-max)))
                     (collapsed-lines (length (split-string plain "\n")))
                     (pos (1+ (string-match "First Section" plain)))
                     (face (get-text-property pos 'face))
                     (mf (get-text-property pos 'mouse-face)))
                ;; Compact 1-row headers (2 headers = 2 lines total, no hollow 6-line bloat).
                (should (= collapsed-lines 2))
                ;; Header hover keeps top border overline and paints a distinct fill.
                (should mf)
                (should (equal (plist-get mf :overline) (plist-get tokens :ui-panel-border)))
                (should (equal (plist-get (plist-get mf :underline) :color)
                               (plist-get tokens :ui-panel-border)))
                (should-not (string-equal-ignore-case
                             (or (plist-get mf :background) "")
                             (plist-get tokens :ui-panel-bg)))
                ;; Primary foreground ink, not muted grey.
                (should (string-match-p (regexp-quote (plist-get tokens :ui-panel-fg))
                                        (format "%S" face)))
                ;; Expanding empty section adds no hollow padded body box.
                (etaf-ui-modern-test-activate runtime "Empty Section")
                (should (equal (etaf-value open) '(empty)))
                (should (= (length (split-string (buffer-substring-no-properties
                                                  (point-min) (point-max))
                                                 "\n"))
                           2))
                ;; Expanding non-empty section reveals body below consistent hairline.
                (etaf-ui-modern-test-activate runtime "First Section")
                (let* ((after (buffer-substring-no-properties (point-min) (point-max)))
                       (p1 (1+ (string-match "First Section" after)))
                       (f1 (format "%S" (get-text-property p1 'face))))
                  (should (string-match-p "Body line" after))
                  (should (string-match-p ":underline" f1)))))
          (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
            (etaf-unmount runtime)))))))

(ert-deftest etaf-ui-button-callback-uses-only-committed-props ()
  "A later sibling failure cannot replace the live Button callback."
  (let ((label (etaf-ref "A"))
        (buffer (generate-new-buffer " *button-commit*"))
        events)
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (lambda ()
             (let ((caption (etaf-value label)))
               (etaf-view
                (column
                 (etaf-ui-button :ref 'button-commit :label caption
                  :on-press (lambda () (push caption events)))
                 (text (expr (if (equal (etaf-value label) "Rejected")
                                 (error "Rejected sibling")
                               "Sibling"))))))))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (etaf-dispatch-event runtime 'button-commit 'press)
            (setf (etaf-value label) "B")
            (etaf-dispatch-event runtime 'button-commit 'press)
            (let ((published (with-current-buffer buffer (buffer-string)))
                  (generation (etaf-runtime-revision runtime)))
              (should-error (setf (etaf-value label) "Rejected"))
              (should (eq generation (etaf-runtime-revision runtime)))
              (should (equal-including-properties
                       published (with-current-buffer buffer (buffer-string)))))
            (etaf-dispatch-event runtime 'button-commit 'press)
            (should (equal '("B" "B" "A") events))
            (setf (etaf-value label) "C")
            (etaf-dispatch-event runtime 'button-commit 'press)
            (should (equal '("C" "B" "B" "A") events))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (kill-buffer buffer))))

(ert-deftest etaf-ui-control-forwards-native-feedback ()
  "Native root attributes reach Ebox through the public Button component."
  (dolist (hover '(nil (:background-color "#abcdef")))
    (let* ((output (ebox-render
                    (etaf-render
                     (etaf-view
                      (box :hover-style '(:background-color "#123456")
                           (etaf-ui-button :label "Custom" :pointer 'arrow :help-echo "Help"
                                        :hover-style hover))))))
           (position (string-match "Custom" output)))
      (should position)
      (should (eq 'arrow (get-text-property position 'pointer output)))
      (should (equal "Help" (get-text-property position 'help-echo output)))
      (if hover
          (should (string-match-p "#abcdef"
                                  (format "%S" (get-text-property position 'mouse-face output))))
        (should-not (get-text-property position 'mouse-face output))))))

(defconst etaf-ui-affordance-test--themes
  '((dark :ui-bg "#101216" :ui-fg "#E9ECF1" :ui-muted-fg "#98A0AC"
          :ui-accent "#5B8DEF" :ui-accent-fg "#FFFFFF" :ui-accent-soft-bg "#1A2436"
          :ui-button-primary-fg "#FFFFFF" :ui-button-primary-bg "#3B6FD4"
          :ui-button-secondary-fg "#9CB8F0" :ui-button-secondary-bg "#1A2436"
          :ui-button-ghost-fg "#C7CDD6")
    (light :ui-bg "#FFFDF8" :ui-fg "#252A2E" :ui-muted-fg "#526174"
           :ui-accent "#2F6FE4" :ui-accent-fg "#FFFFFF" :ui-accent-soft-bg "#DCE7FA"
           :ui-button-primary-fg "#FFFFFF" :ui-button-primary-bg "#2F6FE4"
           :ui-button-secondary-fg "#1F4FB0" :ui-button-secondary-bg "#DCE7FA"
           :ui-button-ghost-fg "#252A2E"))
  "Application themes that name no hover color, one per palette.")

(defun etaf-ui-affordance-test--luminance (color)
  "Return COLOR's relative luminance, or nil when it is not #RRGGBB."
  (when (and (stringp color)
             (string-match
              "\\`#\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\([[:xdigit:]]\\{2\\}\\)\\'"
              color))
    (cl-loop for index in '(1 2 3)
             for weight in '(0.2126 0.7152 0.0722)
             for channel = (/ (string-to-number (match-string index color) 16) 255.0)
             sum (* weight (if (<= channel 0.03928)
                               (/ channel 12.92)
                             (expt (/ (+ channel 0.055) 1.055) 2.4))))))

(defun etaf-ui-affordance-test--contrast (one other)
  "Return the WCAG contrast ratio of colors ONE and OTHER."
  (let* ((first (etaf-ui-affordance-test--luminance one))
         (second (etaf-ui-affordance-test--luminance other))
         (high (max first second))
         (low (min first second)))
    (/ (+ high 0.05) (+ low 0.05))))

(etaf-define-component etaf-ui-affordance-test--themed-button (&key variant theme)
  "Render a Button inside THEME, which names no hover color."
  :setup (etaf-theme-provide theme)
  :render
  (etaf-view
   (etaf-ui-button :ref 'button :variant variant :label "Action" :on-press #'ignore)))

(defun etaf-ui-affordance-test--hover-floor (surface contrast)
  "Return the contrast SURFACE lets a derived hover fill keep.
A surface already at the light or dark extreme cannot step away visibly,
so its visible step only has to clear the readable 4.5:1 floor."
  (let ((luminance (etaf-ui-affordance-test--luminance surface)))
    (if (or (null luminance) (<= luminance 0.02) (>= luminance 0.98))
        (min contrast 4.5)
      contrast)))

(ert-deftest etaf-ui-button-hover-keeps-text-readable ()
  "A Theme without hover tokens still hovers with a readable fill.
The catalog derives the fill from the application's own surface and text
colors: it moves away from the label, so light and dark palettes both keep
at least the resting contrast; a surface already at an extreme steps toward
the label but stays above 4.5:1.  One control must not reuse a fixed tint
across palettes."
  (let (summaries)
    (pcase-dolist (`(,mode . ,theme) etaf-ui-affordance-test--themes)
      (dolist (variant '(ghost secondary primary))
        (let ((fg (plist-get theme (pcase variant
                                     ('ghost :ui-button-ghost-fg)
                                     ('secondary :ui-button-secondary-fg)
                                     (_ :ui-button-primary-fg)))))
          (with-temp-buffer
            (unwind-protect
                (progn
                  (etaf-mount
                   (current-buffer)
                   (etaf-view (etaf-ui-affordance-test--themed-button :variant variant :theme theme)))
                  (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                         (props (etaf-runtime-host-props-for runtime 'button))
                         (pos (etaf-host-ref-position runtime 'button))
                         (hover (plist-get (plist-get props :hover-style) :background-color))
                         (painted-bg
                          (and pos (etaf-ui-label-test--face-value
                                    (buffer-string) pos :background)))
                         (surface (or painted-bg
                                      (plist-get props :background-color)
                                      (plist-get theme :ui-bg)))
                         (rest (etaf-ui-affordance-test--contrast fg surface))
                         (hovered (etaf-ui-affordance-test--contrast fg hover)))
                    (should (stringp hover))
                    ;; The hover is a visible state, not the resting surface.
                    (should-not (equal hover surface))
                    ;; The label keeps its reading away from an extreme
                    ;; surface; an extreme surface still clears 4.5:1.
                    (should (>= hovered
                                (- (etaf-ui-affordance-test--hover-floor surface rest) 0.05)))
                    (push (cons (cons mode variant) hover) summaries)))
              (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
                (etaf-unmount runtime)))))))
    (dolist (variant '(ghost secondary primary))
      (should-not (equal (alist-get (cons 'light variant) summaries nil nil #'equal)
                         (alist-get (cons 'dark variant) summaries nil nil #'equal))))))

(defun etaf-ui-label-test--face-value (string position property)
  "Read PROPERTY from native face plists at POSITION in STRING."
  (let ((face (get-text-property position 'face string)))
    (or (plist-get face property)
        (cl-some (lambda (attributes)
                   (and (listp attributes) (plist-get attributes property)))
                 face))))

(ert-deftest etaf-ui-label-supports-box-geometry-and-text-presentation ()
  "Label accepts geometry and wraps complete text inside its content width."
  (let* ((text "alpha beta gamma")
         (props '(:width (ch 10) :padding ((lh 1) (ch 1))
                  :border ((px 1) solid "#123456") :color "#234567"
                  :font-weight bold :wrap-mode word))
         (actual (ebox-render (etaf-render (etaf-node 'etaf-ui-label (append (list :text text) props) nil))))
         (expected (ebox-render (ebox-build (append (list 'box) props (list text))))))
    (should (equal (substring-no-properties actual) (substring-no-properties expected)))
    (dolist (word '("alpha" "beta" "gamma"))
      (let ((position (string-match word actual)))
        (should position)
        (should (equal "#234567" (etaf-ui-label-test--face-value actual position :foreground)))
        (should (eq 'bold (etaf-ui-label-test--face-value actual position :weight)))))
    (should (> (length (split-string actual "\n")) 3))))

(ert-deftest etaf-ui-label-reflows-reactive-text-and-preserves-following-content ()
  "A constrained Label reflows on content and viewport changes and keeps its ref."
  (let* ((value (etaf-ref "alpha beta gamma"))
         (buffer (generate-new-buffer " *etaf-ui-label-layout*")))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (column :width 'stretch
                    (etaf-ui-label :text value :width 'stretch :ref 'paragraph
                                :wrap-mode 'word :color "#234567")
                    (text "After"))))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (etaf-runtime-refit (etaf-runtime-for-buffer buffer) 8 30)
            (let ((narrow (with-current-buffer buffer (buffer-substring-no-properties (point-min) (point-max)))))
              (should (string-match-p "alpha *\nbeta *\ngamma *\nAfter" narrow))
              (should (etaf-host-ref-bounds runtime 'paragraph)))
            (setf (etaf-value value) "中文内容测试")
            (etaf-runtime-flush runtime)
            (with-current-buffer buffer
              (should (string-match-p "中文内容 *\n测试 *\nAfter" (buffer-substring-no-properties (point-min) (point-max)))))
            (etaf-runtime-refit (etaf-runtime-for-buffer buffer) 20 30)
            (with-current-buffer buffer
              (should (string-match-p "中文内容测试 *\nAfter" (buffer-substring-no-properties (point-min) (point-max)))))
            (should (etaf-host-ref-bounds runtime 'paragraph))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (kill-buffer buffer))))

(defun etaf-ui-reactions-test--control (runtime label)
  "Find the visible control named LABEL in RUNTIME."
  (car (cl-find-if
        (lambda (entry)
          (and (equal label (plist-get (cdr entry) :aria-label))
               (etaf-host-ref-position runtime (car entry))))
        (etaf-runtime-host-props-entries runtime))))

(defun etaf-ui-reactions-test--press (runtime label)
  "Activate the visible control named LABEL in RUNTIME."
  (let ((ref (etaf-ui-reactions-test--control runtime label)))
    (should ref)
    (etaf-focus runtime ref)
    (etaf-activate runtime)))

(ert-deftest etaf-ui-reactions-toggle-chips-and-pick-choices ()
  "Chips toggle their key, keep their width when chosen, and the picker adds one."
  (with-temp-buffer
    (let* ((items (etaf-ref (list (list :key "👍" :label "👍" :count 2)
                                  (list :key "🔥" :label "🔥" :count 1 :chosen t))))
           toggled
           (toggle (lambda (key)
                     (push key toggled)
                     (setf (etaf-value items)
                           (mapcar (lambda (item)
                                     (if (equal key (plist-get item :key))
                                         (plist-put (copy-sequence item) :chosen
                                                    (not (plist-get item :chosen)))
                                       item))
                                   (etaf-value items))))))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 60) :height '(lh 12)
                (etaf-ui-reactions :items items :on-toggle toggle
                                :choices '(("❤" . "❤") ("🎉" . "🎉"))))))
            (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                   (row (lambda ()
                          (save-excursion
                            (goto-char (point-min))
                            (search-forward "🔥")
                            (buffer-substring-no-properties
                             (line-beginning-position) (line-end-position)))))
                   (before (funcall row)))
              (should (string-match-p "👍 2" before))
              (should (etaf-ui-reactions-test--control runtime "🔥 1 (chosen)"))
              (etaf-ui-reactions-test--press runtime "👍 2")
              (should (equal toggled '("👍")))
              (should (etaf-ui-reactions-test--control runtime "👍 2 (chosen)"))
              (should (equal (string-width before) (string-width (funcall row))))
              (should-not (string-match-p "🎉" (buffer-substring-no-properties
                                                (point-min) (point-max))))
              (etaf-ui-reactions-test--press runtime "Add reaction")
              (should (string-match-p "🎉" (buffer-substring-no-properties
                                            (point-min) (point-max))))
              (etaf-ui-reactions-test--press runtime "🎉")
              (should (equal toggled '("🎉" "👍")))
              (should-not (string-match-p "🎉" (buffer-substring-no-properties
                                                (point-min) (point-max))))
              (should-error
               (etaf-mount (generate-new-buffer " *reactions-invalid*")
                           (etaf-view (etaf-ui-reactions :items '((:label "x"))
                                                      :on-toggle #'ignore)))
               :type 'etaf-view-error)
              ;; ETAF View keys are scalars, so a compound key is rejected
              ;; when the items are validated instead of failing the render.
              (should-error
               (etaf-mount (generate-new-buffer " *reactions-compound*")
                           (etaf-view
                            (etaf-ui-reactions
                             :items (list (list :key (cons 'custom "61835609")
                                                :label "✦" :count 1))
                             :on-toggle #'ignore)))
               :type 'etaf-view-error)
              (should-error
               (etaf-mount (generate-new-buffer " *reactions-compound-choice*")
                           (etaf-view
                            (etaf-ui-reactions
                             :items '((:key "👍" :label "👍"))
                             :choices (list (cons (cons 'custom "1") "✦"))
                             :on-toggle #'ignore)))
               :type 'etaf-view-error)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-ui-key-hint-bar-renders-items-and-core-shortcuts ()
  "Key hint bar renders caller items and honors `:show-core'."
  (let ((buf (generate-new-buffer " *etaf-ui-key-hint-bar*")))
    (unwind-protect
        (progn
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 80)
              (etaf-ui-key-hint-bar :items '(("n" . "New") (:key "[g]" :label "Refresh"))))))
          (with-current-buffer buf
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "\\[n\\]" txt))
              (should (string-match-p "New" txt))
              (should (string-match-p "\\[g\\]" txt))
              (should (string-match-p "Refresh" txt))
              (should (string-match-p "Help" txt))))
          (etaf-unmount (etaf-runtime-for-buffer buf))
          (etaf-mount
           buf
           (etaf-view
            (column :width '(ch 80)
              (etaf-ui-key-hint-bar :items '(("q" . "Quit")) :show-core nil))))
          (with-current-buffer buf
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "\\[q\\]" txt))
              (should (string-match-p "Quit" txt))
              (should-not (string-match-p "Help" txt)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf)))
        (etaf-unmount rt))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(provide 'etaf-ui-controls-tests)
;;; etaf-ui-controls-tests.el ends here
