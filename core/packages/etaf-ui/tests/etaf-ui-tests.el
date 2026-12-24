;;; etaf-ui-tests.el --- Public API acceptance -*- lexical-binding: t; -*-

;;; Commentary:
;; Test supported package inputs, outputs, errors and lifecycle.
;; Internal implementation details are outside this contract.

;;; Code:
(require 'cl-lib)
(require 'ert)
(require 'etaf-ui)
(require 'ebox)

(defun etaf-ui-test--text (buffer-name)
  "Return plain text currently published in BUFFER-NAME."
  (with-current-buffer buffer-name
    (string-trim-right (substring-no-properties (buffer-string)))))

(defvar etaf-ui-test-use-count 0)

(etaf-define-behavior etaf-ui-test-press-behavior (&rest attributes)
  "Install a press callback that increments `etaf-ui-test-use-count'."
  (apply #'etaf-behavior-create
         'etaf-ui-test-press
         (append attributes
                 (list :on-press
                       (lambda () (cl-incf etaf-ui-test-use-count))))))

(ert-deftest etaf-ui-button-use-behavior-dispatches-through-host ()
  "Install Button `:use' Behavior and dispatch its merged callback."
  (let ((buffer-name " *etaf-ui-button-use-test*"))
    (setq etaf-ui-test-use-count 0)
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-button :label "Behavior" :ref 'behavior-button
                    :use (list (etaf-ui-test-press-behavior)))))
          (etaf-dispatch-event (etaf-runtime-for-buffer buffer-name)
                               'behavior-button 'press)
          (should (= etaf-ui-test-use-count 1)))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-number-input-validates-and-emits-value ()
  "In-place value editing emits the accepted in-range integer."
  (let ((buffer-name " *etaf-ui-number-input-test*")
        (value 3))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-number-input :label "Rows" :value value :ref 'rows
                               :min 1 :max 10
                               :on-change (lambda (next) (setq value next)))))
          (let ((runtime (etaf-runtime-for-buffer buffer-name))
                (buffer (get-buffer buffer-name)))
            (etaf-dispatch-event runtime 'rows 'press)
            (should (etaf-text-input-active-p runtime))
            (switch-to-buffer buffer)
            (execute-kbd-macro (kbd "DEL 7"))
            (etaf-text-input-end)
            (should (= 7 value))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-number-input-stays-inline-in-a-wrapping-row ()
  "A number input keeps its steppers and value on one row in a grid form.
The settings grid places the control beside its caption; Ebox measures a
stretching flex child at the whole row, so the number input's embedded field
sizes its row to its own content instead of wrapping."
  (let ((buffer-name " *etaf-ui-number-input-row-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-node
            'grid
            (list :width 'stretch :grid-template-columns '((ch 18) (fr 1))
                  :column-gap '(ch 2) :align-items 'center)
            (list (etaf-node 'etaf-ui-label
                             (list :text "Outer gap" :variant 'muted) nil)
                  (etaf-node 'etaf-ui-number-input
                             (list :label "Outer gap" :value 1
                                   :min 0 :max 4 :hide-label t)
                             nil)))
           '(:viewport-width 600 :viewport-height 20))
          (with-current-buffer (get-buffer buffer-name)
            (should (= 1 (length (split-string
                                  (buffer-substring-no-properties
                                   (point-min) (point-max))
                                  "\n" t))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-button-keeps-its-label-on-one-line ()
  "A Button does not shrink below its label in a narrow Flex line."
  (let ((buffer-name " *etaf-ui-button-shrink-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-node 'box (list :width '(ch 15))
             (list (etaf-node 'flex (list :flex-direction 'row)
                     (list (etaf-node 'etaf-ui-button
                                      (list :label "Run again" :variant 'primary
                                            :on-press #'ignore)
                                      nil)
                           (etaf-node 'etaf-ui-button
                                      (list :label "Stop" :variant 'ghost
                                            :on-press #'ignore)
                                      nil))))))
          (should (string-match-p "Run again" (etaf-ui-test--text buffer-name))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(etaf-define-component etaf-ui-test--hover-token-buttons ()
  "Buttons inside a Theme that names each variant's hover color."
  :setup (etaf-theme-provide '(:ui-button-primary-hover-bg "#123456"
                               :ui-button-ghost-hover-bg "#654321"))
  :render
  (etaf-view
   (column :width '(ch 30)
     (etaf-ui-button :label "Run again" :variant 'primary :on-press #'ignore)
     (etaf-ui-button :label "Stop" :variant 'ghost :on-press #'ignore)
     (etaf-ui-button :label "Chosen" :variant 'secondary :aria-selected t
                  :on-press #'ignore))))

(ert-deftest etaf-ui-button-hover-uses-the-variant-token ()
  "A Button paints its variant's hover background from the provided token."
  (let ((buffer-name " *etaf-ui-button-hover-test*"))
    (unwind-protect
        (progn
          (etaf-mount buffer-name (etaf-view (etaf-ui-test--hover-token-buttons)))
          (with-current-buffer buffer-name
            (dolist (case '(("Run again" . "#123456") ("Stop" . "#654321")))
              (let* ((position (1+ (string-match (car case) (buffer-string))))
                     (face (get-text-property position 'mouse-face)))
                (should (equal (cdr case) (plist-get face :background)))))
            ;; A selected control keeps its selected surface, hover or not.
            (let ((position (1+ (string-match "Chosen" (buffer-string)))))
              (should-not (get-text-property position 'mouse-face)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(etaf-define-component etaf-ui-test--custom-surface-buttons ()
  "A Button with a custom surface next to one that uses the hover token."
  :setup (etaf-theme-provide '(:ui-button-ghost-hover-bg "#272727"
                               :ui-bg "#0F0F0F"))
  :render
  (etaf-view
   (flex :flex-direction 'row :column-gap '(ch 2)
     (etaf-ui-button :ref 'custom :label "Chip" :variant 'ghost
                  :bgcolor "#272727" :on-press #'ignore)
     (etaf-ui-button :ref 'token :label "Ghost" :variant 'ghost :on-press #'ignore))))

(ert-deftest etaf-ui-button-derives-hover-fill-from-a-custom-surface ()
  "A custom Button surface derives a visibly different hover fill."
  (let ((buffer-name " *etaf-ui-button-custom-hover-test*"))
    (unwind-protect
        (progn
          (etaf-mount buffer-name (etaf-view (etaf-ui-test--custom-surface-buttons)))
          (let* ((runtime (etaf-runtime-for-buffer buffer-name))
                 (custom-props (etaf-runtime-host-props-for runtime 'custom))
                 (token-props (etaf-runtime-host-props-for runtime 'token))
                 (custom (plist-get custom-props :hover-style))
                 (token (plist-get token-props :hover-style)))
            ;; The surface keeps its resting color but no longer hovers with
            ;; the same one: it derives a fill from that surface.
            (should (equal (plist-get custom-props :background-color) "#272727"))
            (should (stringp (plist-get custom :background-color)))
            (should-not (equal (plist-get custom :background-color) "#272727"))
            ;; A surface without an inline color still reads the variant token.
            (should (equal (plist-get token :background-color) "#272727"))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-button-focus-uses-a-visible-cue ()
  "Keyboard focus fills a Button and leaves its label decoration alone."
  (let ((buffer-name " *etaf-ui-button-focus-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (flex :flex-direction 'row :column-gap '(ch 2)
              (etaf-ui-button :ref 'ghost :label "Action"
                           :variant 'ghost :on-press #'ignore)
              (etaf-ui-button :ref 'filled :label "Filled" :variant 'primary
                           :bgcolor "#224466" :on-press #'ignore))))
          (let* ((runtime (etaf-runtime-for-buffer buffer-name))
                 (buffer (get-buffer buffer-name))
                 (face-at (lambda (label)
                            (with-current-buffer buffer
                              (goto-char (point-min))
                              (search-forward label)
                              (format "%S" (get-text-property (1- (point)) 'face))))))
            (etaf-focus runtime 'ghost)
            (let ((face (funcall face-at "Action")))
              (should-not (string-match-p ":underline" face))
              (should (string-match-p ":background" face)))
            ;; A control with its own inline surface keeps that surface: one
            ;; state rule changes the fill only, never the label decoration.
            (etaf-focus runtime 'filled)
            (let ((face (funcall face-at "Filled")))
              (should-not (string-match-p ":underline" face))
              (should (string-match-p "224466" face)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(etaf-define-component etaf-ui-test--focus-variant-buttons ()
  "Primary, secondary, ghost, and explicit-bgcolor buttons under known tokens."
  :setup
  (etaf-theme-provide
   '(:ui-button-primary-bg "#2F6FE4"
     :ui-button-primary-hover-bg "#1D4ED8"
     :ui-button-secondary-bg "#DCE7FA"
     :ui-button-secondary-hover-bg "#BFDBFE"
     :ui-button-ghost-hover-bg "#EAE6DF"))
  :view
  (row :item-gap '(ch 2)
    (etaf-ui-button :ref 'p :label "PrimaryBtn" :variant 'primary :on-press #'ignore)
    (etaf-ui-button :ref 's :label "SecondaryBtn" :variant 'secondary :on-press #'ignore)
    (etaf-ui-button :ref 'g :label "GhostBtn" :variant 'ghost :on-press #'ignore)
    (etaf-ui-button :ref 'o :label "OverrideBtn" :variant 'primary
                    :bgcolor "#335577" :on-press #'ignore)))

(ert-deftest etaf-ui-button-variants-highlight-on-focus-unless-bgcolor-overridden ()
  "Primary, secondary, and ghost buttons apply `:focus' fills; `:bgcolor' wins."
  (let ((buffer-name " *etaf-ui-button-variant-focus-test*"))
    (unwind-protect
        (progn
          (etaf-mount buffer-name (etaf-view (etaf-ui-test--focus-variant-buttons)))
          (let* ((runtime (etaf-runtime-for-buffer buffer-name))
                 (buffer (get-buffer buffer-name))
                 (bg-at
                  (lambda (label)
                    (with-current-buffer buffer
                      (save-excursion
                        (goto-char (point-min))
                        (search-forward label)
                        (let ((face (get-text-property (1- (point)) 'face)))
                          (cond
                           ((and (listp face) (keywordp (car face)))
                            (plist-get face :background))
                           ((listp face)
                            (cl-some (lambda (f)
                                       (and (listp f) (plist-get f :background)))
                                     face))))))))
                 (sizes-before
                  (mapcar (lambda (r) (etaf-host-ref-size runtime r))
                          '(p s g o))))
            ;; Default variants emit no inline `:background-color' Host prop.
            (dolist (r '(p s g))
              (should-not (plist-get (etaf-runtime-host-props-for runtime r)
                                     :background-color)))
            (should (equal "#335577"
                           (plist-get (etaf-runtime-host-props-for runtime 'o)
                                      :background-color)))
            (should (equal "#2F6FE4" (funcall bg-at "PrimaryBtn")))
            (should (equal "#DCE7FA" (funcall bg-at "SecondaryBtn")))
            (should-not (funcall bg-at "GhostBtn"))
            (should (equal "#335577" (funcall bg-at "OverrideBtn")))
            ;; Focusing each variant paints its distinct focus token without moving boxes.
            (etaf-focus runtime 'p)
            (should (equal "#1D4ED8" (funcall bg-at "PrimaryBtn")))
            (etaf-focus runtime 's)
            (should (equal "#2F6FE4" (funcall bg-at "PrimaryBtn")))
            (should (equal "#BFDBFE" (funcall bg-at "SecondaryBtn")))
            (etaf-focus runtime 'g)
            (should (equal "#EAE6DF" (funcall bg-at "GhostBtn")))
            ;; Explicit caller `:bgcolor' overrides the component `:focus' style.
            (etaf-focus runtime 'o)
            (should (equal "#335577" (funcall bg-at "OverrideBtn")))
            (should (equal sizes-before
                           (mapcar (lambda (r) (etaf-host-ref-size runtime r))
                                   '(p s g o))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-button-disabled-preserves-explicit-theme-surface ()
  "A disabled Button keeps explicit dark presentation props in its surface."
  (let ((buffer-name " *etaf-ui-themed-disabled-button-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-button :label "Unavailable" :ref 'themed-disabled
                    :disabled t :color "#F4F7FF" :bgcolor "#202C42"
                    :border "#34435A")))
          (let ((position
                 (with-current-buffer buffer-name
                   (goto-char (point-min))
                   (search-forward "Unavailable")
                   (1- (point)))))
            (with-current-buffer buffer-name
              (let ((face (get-text-property position 'face)))
                (should (string-match-p "#202C42" (format "%S" face)))
                (should (string-match-p "#F4F7FF" (format "%S" face)))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-pagination-is-readable-and-boundary-safe ()
  "Pagination renders labeled controls, stable refs, and page boundaries."
  (let* ((source (etaf-data-memory-source
                  '((:id 1) (:id 2) (:id 3) (:id 4) (:id 5))
                  :id-key :id))
         (controller (etaf-data-controller source :page-size 2 :auto-load t))
         (buffer-name " *etaf-ui-pagination-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-pagination :controller controller
                        :previous-ref 'page-previous
                        :next-ref 'page-next)))
          (should (string-match-p "Page 1 / 3" (etaf-ui-test--text buffer-name)))
          (should (string-match-p "‹ Previous" (etaf-ui-test--text buffer-name)))
          (should (string-match-p "Next ›" (etaf-ui-test--text buffer-name)))
          ;; Live Ebox windows reserve two pixels for the exclusive display
          ;; boundary; the pager must stay inside the corresponding 360px row.
          (etaf-runtime-refit (etaf-runtime-for-buffer (get-buffer buffer-name)) 358 20)
          (with-current-buffer buffer-name
            (goto-char (point-min))
            (while (< (point) (point-max))
              (should (<= (ebox-string-pixel-width
                           (buffer-substring (line-beginning-position)
                                             (line-end-position)))
                          360))
              (forward-line 1)))
          (etaf-dispatch-event (etaf-runtime-for-buffer buffer-name)
                               'page-next 'press)
          (should (string-match-p "Page 2 / 3" (etaf-ui-test--text buffer-name)))
          (etaf-dispatch-event (etaf-runtime-for-buffer buffer-name)
                               'page-previous 'press)
          (should (string-match-p "Page 1 / 3" (etaf-ui-test--text buffer-name)))
          (should-error
           (etaf-dispatch-event (etaf-runtime-for-buffer buffer-name)
                                'page-previous 'press)
           :type 'etaf-event-error))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-pagination-composes-inside-a-grid-track ()
  "Pagination must distribute free space inside its assigned Grid track."
  (let* ((source (etaf-data-memory-source
                  '((:id 1) (:id 2) (:id 3) (:id 4) (:id 5))
                  :id-key :id))
         (controller (etaf-data-controller source :page-size 2 :auto-load t))
         (buffer-name " *etaf-ui-pagination-grid-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (grid :width '(px 360)
                  :grid-template-columns '((px 80) (px 200) (px 80))
             (text "Left")
             (column
                  :width 'stretch :padding '((lh 0) (ch 2)) :border "#CBD5E1"
              (etaf-ui-pagination :controller controller
                          :previous-ref 'nested-page-previous
                          :next-ref 'nested-page-next))
             (text "Right"))))
          (with-current-buffer buffer-name
            (goto-char (point-min))
            (while (< (point) (point-max))
              (should (<= (ebox-string-pixel-width
                           (buffer-substring (line-beginning-position)
                                             (line-end-position)))
                          360))
              (forward-line 1))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-data-grid-keeps-long-cells-on-one-line ()
  "Long tabular values use an ellipsis instead of increasing row height."
  (let* ((source (etaf-data-memory-source
                  '((:id 1 :title "The Cathedral and the Bazaar"))
                  :id-key :id))
         (controller (etaf-data-controller source :page-size 10 :auto-load t))
         (buffer-name " *etaf-ui-grid-truncation-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-data-grid
             :controller controller
             :columns '((:key :title :label "Title" :width 22))
             :row-key (lambda (row) (plist-get row :id)))))
          (let ((text (etaf-ui-test--text buffer-name)))
            (should (string-match-p "The Cathedral and the…" text))
            (should-not (string-match-p "The Cathedral and the Bazaar" text))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-data-grid-converts-character-columns-and-keeps-air ()
  "Character column descriptors become pixel widths with a stable gap."
  (let* ((source (etaf-data-memory-source
                  '((:id 1 :progress 64 :kind "Essay")) :id-key :id))
         (controller (etaf-data-controller source :auto-load t))
         (buffer-name " *etaf-ui-grid-column-unit-test*"))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-data-grid
             :controller controller
             :columns '((:key :progress :label "Progress" :width 8)
                        (:key :kind :label "Kind" :width 7))
             :row-key (lambda (row) (plist-get row :id)))))
          (should (string-match-p "Progress[[:space:]]+Kind"
                                  (etaf-ui-test--text buffer-name))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-data-grid-rejects-nil-row-ref ()
  "Reject an interactive row-ref callback that returns nil."
  (let* ((source (etaf-data-memory-source '((:id 1 :name "Ada"))
                                          :id-key :id))
         (controller (etaf-data-controller source :auto-load t))
         (buffer-name " *etaf-ui-grid-nil-row-ref-test*"))
    (unwind-protect
        (should-error
         (etaf-mount
          buffer-name
          (etaf-view
           (etaf-ui-data-grid
            :controller controller
            :columns '((:key :id :label "ID"))
            :row-key (lambda (row) (plist-get row :id))
            :row-ref (lambda (_row) nil)
            :on-row-press (lambda (_row) t)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-data-grid-projects-loading-error-and-empty ()
  "Project the Data Controller loading, error, and empty states."
  (dolist (case '((loading . "Loading custom")
                  (error . "Error custom")
                  (empty . "Empty custom")))
    (let* ((source (etaf-data-source
                    :load (lambda (&rest _args)
                            (pcase (car case)
                              ('loading (etaf-async (lambda (_yes _no) nil)))
                              ('error (error "source unavailable"))
                              (_ '(:items nil))))))
           (controller (etaf-data-controller source))
           (buffer-name (format " *etaf-ui-grid-%s-test*" (car case))))
      (unwind-protect
          (progn
            (if (eq (car case) 'error)
                (should-error (etaf-data-load controller))
              (etaf-data-load controller))
            (etaf-mount
             buffer-name
             (etaf-view
              (etaf-ui-data-grid
               :controller controller
               :columns '((:key :id :label "ID"))
               :row-key (lambda (row) (plist-get row :id))
               :loading-label (when (eq (car case) 'loading)
                                (cdr case))
               :error-label (when (eq (car case) 'error)
                              (cdr case))
               :empty-label (when (eq (car case) 'empty)
                              (cdr case)))))
            (should (string-match-p (regexp-quote (cdr case))
                                    (etaf-ui-test--text buffer-name))))
        (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
          (etaf-unmount runtime))
        (etaf-data-stop controller)
        (when-let* ((buffer (get-buffer buffer-name)))
          (kill-buffer buffer))))))

(ert-deftest etaf-ui-data-controls-render-async-refresh-and-cancellation ()
  "Pending reads/writes and failures retain accepted rows, actions and focus."
  (let* (resolve complete-write picked
         (controller
          (etaf-data-controller
           (etaf-data-source
            :load (lambda (&rest _args)
                    (etaf-async (lambda (yes _no) (setq resolve yes) nil)))
            :mutate (lambda (&rest _args)
                      (etaf-async (lambda (yes _no) (setq complete-write yes) nil))))
           :page-size 1 :initial-result '(:items ((:id 1 :name "Ada")) :total 2)))
         (buffer (generate-new-buffer " *async-grid*")))
    (unwind-protect
        (progn
          (etaf-mount buffer
                      (etaf-view
                       (column
                         (etaf-ui-data-grid :controller controller
                                         :columns '((:key :name :label "Name"))
                                         :row-key (lambda (row) (plist-get row :id))
                                         :row-ref (lambda (_row) 'row)
                                         :on-row-press (lambda (row) (setq picked (plist-get row :name))))
                         (etaf-ui-pagination :controller controller :previous-ref 'previous :next-ref 'next))))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (etaf-data-load controller)
            (should (string-match-p "Refreshing" (etaf-ui-test--text buffer)))
            (should (string-match-p "Ada" (etaf-ui-test--text buffer)))
            (should (plist-get (etaf-runtime-host-props-for runtime 'next) :disabled))
            (etaf-dispatch-event runtime 'row 'press)
            (should (equal "Ada" picked))
            (etaf-data-cancel controller)
            (should (string-match-p "Loading cancelled" (etaf-ui-test--text buffer)))
            (should (string-match-p "Ada" (etaf-ui-test--text buffer)))
            (setq picked nil)
            (etaf-dispatch-event runtime 'row 'press)
            (should (equal "Ada" picked))
            (should-not (plist-get (etaf-runtime-host-props-for runtime 'next) :disabled))
            (etaf-data-load controller)
            (funcall resolve '(:items ((:id 1 :name "Grace")) :total 2))
            (should-not (string-match-p "Refreshing" (etaf-ui-test--text buffer)))
            (should (string-match-p "Grace" (etaf-ui-test--text buffer)))
            (etaf-dispatch-event runtime 'row 'press)
            (should (equal "Grace" picked))
            (etaf-focus runtime 'row)
            (etaf-data-mutate controller 'update nil)
            (should (string-match-p "Loading" (etaf-ui-test--text buffer)))
            (should (string-match-p "Grace" (etaf-ui-test--text buffer)))
            (should (eq 'row (etaf-focused-host-ref runtime)))
            (funcall complete-write '(:certainty rolled-back :error (error "Write rejected")))
            (should (string-match-p "Unable to load" (etaf-ui-test--text buffer)))
            (should (string-match-p "Grace" (etaf-ui-test--text buffer)))
            (setq picked nil)
            (etaf-dispatch-event runtime 'row 'press)
            (should (equal "Grace" picked))
            (etaf-data-load controller)
            (funcall resolve '(:items nil :total 0))
            (should (string-match-p "No data" (etaf-ui-test--text buffer)))
            (etaf-data-load controller)
            (should (string-match-p "Refreshing" (etaf-ui-test--text buffer)))
            (should (string-match-p "No data" (etaf-ui-test--text buffer)))
            (funcall resolve '(:items nil :total 0))
            (should-not (string-match-p "Refreshing" (etaf-ui-test--text buffer)))))
      (when (etaf-runtime-for-buffer buffer) (etaf-unmount (etaf-runtime-for-buffer buffer)))
      (etaf-data-stop controller)
      (kill-buffer buffer))))

(ert-deftest etaf-ui-data-grid-requires-stable-row-key ()
  "Reject a DataGrid that cannot identify retained rows."
  (let* ((source (etaf-data-memory-source
                  '((:id 1 :name "Ada"))
                  :id-key :id))
         (controller (etaf-data-controller source :auto-load t))
         (buffer-name " *etaf-ui-grid-row-key-test*"))
    (unwind-protect
        (should-error
         (etaf-mount
          buffer-name
          (etaf-view
           (etaf-ui-data-grid
            :controller controller
            :columns '((:key :id :label "ID"))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-data-grid-rejects-nil-row-key ()
  "Reject a DataGrid row-key function that returns no identity."
  (let* ((source (etaf-data-memory-source
                  '((:id 1 :name "Ada"))
                  :id-key :id))
         (controller (etaf-data-controller source :auto-load t))
         (buffer-name " *etaf-ui-grid-nil-row-key-test*"))
    (unwind-protect
        (should-error
         (etaf-mount
          buffer-name
          (etaf-view
           (etaf-ui-data-grid
            :controller controller
            :columns '((:key :id :label "ID"))
            :row-key (lambda (_row) nil)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(defun etaf-ui-pagination-test--controller ()
  "Return an independently loaded three-page Controller."
  (etaf-data-controller
   (etaf-data-memory-source '((:id 1) (:id 2) (:id 3)) :id-key :id)
   :page-size 1 :auto-load t))

(ert-deftest etaf-ui-pagination-wraps-complete-controls-in-narrow-space ()
  "A narrow allocation wraps whole controls without clipping page text."
  (let ((controller (etaf-ui-pagination-test--controller))
        (buffer (generate-new-buffer " *pagination-narrow*")))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (etaf-ui-pagination :controller controller
                             :previous-ref 'previous :next-ref 'next)))
          (dolist (width '(280 180 140))
            (etaf-runtime-refit (etaf-runtime-for-buffer buffer) width 30)
            (with-current-buffer buffer
              (let ((text (buffer-string)))
                (dolist (label '("‹ Previous" "Next ›" "Page 1 / 3" "1–1 of 3"))
                  (should (string-match-p (regexp-quote label) text))))
              (goto-char (point-min))
              (while (< (point) (point-max))
                (should (<= (ebox-string-pixel-width
                             (buffer-substring (line-beginning-position)
                                               (line-end-position)))
                            (+ width 2)))
                (forward-line 1)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (etaf-data-stop controller)
      (kill-buffer buffer))))

(ert-deftest etaf-ui-pagination-keeps-explicit-colors-and-semantic-defaults ()
  "Explicit colors remain effective without replacing omitted variant defaults."
  (dolist (styles '(nil (:color "#F01234" :bgcolor "#123456"
                        :border ((px 1) solid "#ABCDEF"))))
    (let ((controller (etaf-ui-pagination-test--controller)))
      (with-temp-buffer
        (unwind-protect
            (progn
              (etaf-data-set-page controller 2)
              (etaf-mount
               (current-buffer)
               (etaf-node
                'column nil
                (list (etaf-node 'etaf-ui-button
                                 '(:label "Reference" :ref reference
                                   :variant secondary) nil)
                      (etaf-node 'etaf-ui-button
                                 '(:label "Disabled" :ref disabled :disabled t) nil)
                      (etaf-node 'etaf-ui-pagination
                                 (append (list :controller controller
                                               :previous-ref 'previous :next-ref 'next)
                                         styles)
                                 nil))))
              (let* ((runtime (etaf-runtime-for-buffer (current-buffer)))
                     (reference (etaf-runtime-host-props-for runtime 'reference))
                     (disabled (etaf-runtime-host-props-for runtime 'disabled)))
                (dolist (ref '(previous next))
                  (let ((props (etaf-runtime-host-props-for runtime ref)))
                    (should (equal (plist-get props :color)
                                   (or (plist-get styles :color)
                                       (plist-get reference :color))))
                    (should (equal (plist-get props :background-color)
                                   (or (plist-get styles :bgcolor)
                                       (plist-get reference :background-color))))
                    (when styles
                      (should (equal (plist-get props :border)
                                     (plist-get styles :border))))))
                (etaf-dispatch-event runtime 'previous 'press)
                (let ((props (etaf-runtime-host-props-for runtime 'previous)))
                  (should (plist-get props :disabled))
                  (should (equal (plist-get props :color) (plist-get disabled :color)))
                  (should (equal (plist-get props :background-color)
                                 (or (plist-get styles :bgcolor)
                                     (plist-get disabled :background-color)))))))
          (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
            (etaf-unmount runtime))
          (etaf-data-stop controller))))))

(defun etaf-ui-grid-composition-test--visible (text)
  "Return TEXT's visible content, geometry and paint."
  (list (substring-no-properties text)
        (cl-loop for position below (length text)
                 collect (list (get-text-property position 'face text)
                               (get-text-property position 'display text)))))

(ert-deftest etaf-ui-grid-and-table-share-row-presentation ()
  "Data rows keep their ordinary fields and share Table layout and selection."
  (let* ((rows '((:id 1 :name "Ada" :etaf-data-grid-state error :text "Business data")
                 (:id 2 :name "Lin")))
         (controller (etaf-data-controller
                      (etaf-data-memory-source rows :id-key :id) :auto-load t)))
    (unwind-protect
        (progn
          (etaf-data-select-one controller 1)
          (dolist (width '(12 (fr 1)))
            (let* ((columns (list (list :key :name :label "Name" :width width)))
                   (table (ebox-render (etaf-render
                           (etaf-view
                            (etaf-ui-table :rows rows :columns columns
                                        :row-key (lambda (row) (plist-get row :id))
                                        :row-selected-p (lambda (row) (= (plist-get row :id) 1))
                                        :on-row-press #'ignore)))))
                   (grid (ebox-render (etaf-render
                          (etaf-view
                           (etaf-ui-data-grid :controller controller :columns columns
                                           :row-key (lambda (row) (plist-get row :id))
                                           :on-row-press #'ignore))))))
              (should (string-match-p "Ada" grid))
              (should-not (string-match-p "Business data" grid))
              (should (equal (etaf-ui-grid-composition-test--visible table)
                             (etaf-ui-grid-composition-test--visible grid))))))
      (etaf-data-stop controller))))

(ert-deftest etaf-ui-grid-rows-use-framework-identity-and-callbacks ()
  "Two grids retain separate row targets and publish current callback inputs."
  (let* ((rows '((:id 1 :name "Ada") (:id 2 :name "Lin")))
         (controller
          (etaf-data-controller
           (etaf-data-source :load (lambda (&rest _args) (list :items rows)))
           :item-key (lambda (row) (plist-get row :id)) :auto-load t))
         picked
         (callback (etaf-ref (lambda (row) (setq picked (list 'left (plist-get row :name))))))
         (buffer (generate-new-buffer " *grid-composition*")))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (column
              (etaf-ui-data-grid
               :controller controller :columns '((:key :name :width 12))
               :row-key (lambda (row) (plist-get row :id))
               :on-row-press (etaf-value callback))
              (etaf-ui-data-grid
               :controller controller :columns '((:key :name :width 12))
               :row-key (lambda (row) (plist-get row :id))
               :on-row-press (lambda (row) (setq picked (list 'right (plist-get row :name))))))))
          (let ((runtime (etaf-runtime-for-buffer buffer)) refs)
            ;; Each grid body is one Tab stop; Down moves between its rows.
            (with-current-buffer buffer
              (etaf-focus runtime)
              (dotimes (grid 2)
                (when (= grid 1) (etaf-focus-next runtime))
                (push (etaf-focused-host-ref runtime) refs)
                (call-interactively (key-binding (kbd "<down>") t))
                (push (etaf-focused-host-ref runtime) refs)))
            (setq refs (nreverse refs))
            (should (= 4 (length (delete-dups (copy-sequence refs)))))
            (etaf-focus runtime (car refs))
            (etaf-activate runtime)
            (should (equal picked '(left "Ada")))
            (setq rows '((:id 2 :name "Lin") (:id 1 :name "Ada updated")))
            (etaf-data-load controller)
            (should (equal (car refs) (etaf-focused-host-ref runtime)))
            (etaf-activate runtime)
            (should (equal picked '(left "Ada updated")))
            (setf (etaf-value callback)
                  (lambda (row) (setq picked (list 'updated (plist-get row :name)))))
            (etaf-activate runtime)
            (should (equal picked '(updated "Ada updated")))
            (etaf-focus runtime (nth 2 refs))
            (etaf-activate runtime)
            (should (equal picked '(right "Ada updated")))
            (setq rows '((:id 2 :name "Lin")))
            (etaf-data-load controller)
            (should-not (etaf-host-ref-position runtime (car refs)))
            (should-not (etaf-host-ref-position runtime (nth 2 refs)))
            (etaf-focus runtime (cadr refs))
            (etaf-activate runtime)
            (should (equal picked '(updated "Lin")))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (etaf-data-stop controller)
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(provide 'etaf-ui-tests)
;;; etaf-ui-tests.el ends here
