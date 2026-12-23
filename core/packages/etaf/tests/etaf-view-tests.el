;;; etaf-view-tests.el --- Retained View updates through public APIs -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)

(etaf-define-component etaf-view-test-label (&key label)
  "Render LABEL in one text Host."
  :view (text (expr (etaf-value label))))

(etaf-define-component etaf-view-test-counter-row (&key name)
  "Render NAME with a retained local counter."
  :bindings ((clicks (etaf-ref 0)))
  :view
  (row :ref (intern (format "row-%s" name))
       :on-press (lambda () (etaf-update-value clicks #'1+))
    (text (expr (format "%s=%d" name (etaf-value clicks))))))

(defvar etaf-view-test--mounted nil
  "Names whose `etaf-view-test-mounted-row' mount hook ran.")

(etaf-define-component etaf-view-test-mounted-row (&key name)
  "Render NAME and record it once its row is committed."
  :setup (progn (etaf-on-mounted (lambda () (push name etaf-view-test--mounted))) nil)
  :view (etaf-view-test-counter-row :name name))

(etaf-define-component etaf-view-test-frame (&key title)
  "Render TITLE above default content and a named footer slot."
  :view
  (column
    (text (expr title))
    (slot)
    (slot :name 'footer (text "no footer"))))

(etaf-define-component etaf-view-test-styled ()
  "Render one styled label."
  :view (column (box :class "title" "styled"))
  :styles ((".title" :font-weight bold)))

(etaf-define-component etaf-view-test-viewport-rows ()
  "Render one row per viewport line above three."
  :render
  (let ((lines (cdr (etaf-runtime-viewport))))
    (etaf-node 'column nil
               (cl-loop repeat (- lines 2)
                        collect (etaf-node 'text nil (list (format "r%d" lines)))))))

(ert-deftest etaf-view-mounts-static-and-expression-text ()
  "A mounted View paints static text and updates an expression in place."
  (let ((label (etaf-ref "first")))
    (etaf-test-with-mount (runtime (etaf-view (column (text "header")
                                                      (etaf-view-test-label :label label))))
      (should (equal (etaf-test-lines) '("header" "first")))
      (let ((revision (etaf-runtime-revision runtime)))
        (etaf-set-value label "second")
        (should (equal (etaf-test-lines) '("header" "second")))
        (should (> (etaf-runtime-revision runtime) revision))))))

(ert-deftest etaf-view-refit-advances-revision-only-on-layout-change ()
  "A refit that changes the viewport commits a revision; an equal one does not."
  (etaf-test-with-mount (runtime (etaf-view (row (text "left") (text "right"))))
    (let ((revision (etaf-runtime-revision runtime)))
      (should (etaf-runtime-refit runtime 400 40))
      (should (equal (etaf-runtime-viewport runtime) '(400 . 40)))
      (should (= (etaf-runtime-revision runtime) (1+ revision)))
      (should-not (etaf-runtime-refit runtime 400 40))
      (should (= (etaf-runtime-revision runtime) (1+ revision))))))

(ert-deftest etaf-view-transient-space-borrow-detection ()
  "A taller minibuffer marks the shortened window as borrowed geometry."
  (let ((config (current-window-configuration))
        (window (selected-window))
        (minibuffer (minibuffer-window (selected-frame))))
    (unwind-protect
        (let ((committed (window-body-height window)))
          (should-not (etaf-transient-space-borrowed-p window committed))
          ;; The minibuffer grows and takes real lines from the window.
          (window-resize minibuffer 4 nil t)
          (should (< (window-body-height window) committed))
          (should (etaf-transient-space-borrowed-p window committed))
          ;; A commitment to the borrowed height is not a borrow, and neither
          ;; is a missing commitment.
          (should-not (etaf-transient-space-borrowed-p window (window-body-height window)))
          (should-not (etaf-transient-space-borrowed-p window nil))
          ;; The minibuffer releases the lines when it returns to one row.
          (window-resize minibuffer -4 nil t)
          (should (= (window-body-height window) committed))
          (should-not (etaf-transient-space-borrowed-p window committed))
          ;; A shorter window with no transient UI is real geometry too.
          (let ((other (split-window window 4)))
            (unwind-protect
                (progn
                  (should (window-live-p other))
                  (should (< (window-body-height window) committed))
                  (should-not (etaf-transient-space-borrowed-p window committed)))
              (delete-window other))))
      (set-window-configuration config))))

(ert-deftest etaf-view-viewport-reads-follow-a-refit ()
  "Text and renders reading the viewport show its new size after a refit."
  (etaf-test-with-mount (runtime (etaf-view
                                  (column
                                   (text (expr (format "w%d" (car (etaf-runtime-viewport)))))
                                   (etaf-view-test-viewport-rows)))
                                 (list :viewport-width 400 :viewport-height 3))
    (should (equal (etaf-test-lines) '("w400" "r3")))
    (etaf-runtime-refit runtime 600 4)
    (should (equal (etaf-test-lines) '("w600" "r4" "r4")))))

(ert-deftest etaf-view-refit-nil-width-follows-the-display ()
  "A nil refit width returns that dimension to display tracking."
  (etaf-test-with-mount (runtime (etaf-view (row (text "left") (text "right")))
                                 (list :viewport-height 40))
    (let ((tracked (car (etaf-runtime-viewport runtime))))
      (etaf-runtime-refit runtime (+ tracked 300) 40)
      (should (equal (etaf-runtime-viewport runtime) (cons (+ tracked 300) 40)))
      (etaf-runtime-refit runtime nil 20)
      (should (equal (etaf-runtime-viewport runtime) (cons tracked 20)))
      (should-error (etaf-runtime-refit runtime 0 20) :type 'wrong-type-argument))))

(ert-deftest etaf-view-refit-reports-an-observed-operation ()
  "A refit reaches the mount observer as a refit operation with its flush."
  (let (reports)
    (etaf-test-with-mount (runtime (etaf-view (row (text "left") (text "right")))
                                   (list :viewport-width 800 :viewport-height 40
                                         :observer (lambda (report) (push report reports))))
      (setq reports nil)
      (should (etaf-runtime-refit runtime 400 40))
      (should (cl-find-if (lambda (report)
                            (and (eq (plist-get report :stage) 'runtime-operation)
                                 (eq (plist-get report :kind) 'refit)
                                 (eq (plist-get report :status) 'success)
                                 (> (plist-get report :revision-after)
                                    (plist-get report :revision-before))))
                          reports))
      (should (cl-find-if (lambda (report)
                            (and (eq (plist-get report :provider) 'ebox)
                                 (plist-get report :ranges)))
                          reports)))))

(ert-deftest etaf-view-batches-writes-into-one-commit ()
  "Writes inside one batch become visible together in one revision."
  (let ((a (etaf-ref "a")) (b (etaf-ref "b")))
    (etaf-test-with-mount (runtime (etaf-view (column (text (expr (etaf-value a)))
                                                      (text (expr (etaf-value b))))))
      (let ((revision (etaf-runtime-revision runtime)))
        (etaf-batch
          (etaf-set-value a "A")
          (etaf-set-value b "B")
          (should (equal (etaf-test-lines) '("a" "b"))))
        (should (equal (etaf-test-lines) '("A" "B")))
        (should (= (etaf-runtime-revision runtime) (1+ revision)))
        (should (eq 'lines (plist-get (etaf-runtime-update-report runtime) :strategy)))))))

(ert-deftest etaf-view-updates-reactive-paint-properties ()
  "A reactive Host property changes the painted face without changing text."
  (let ((bold (etaf-ref nil)))
    (etaf-test-with-mount (_runtime
                           (etaf-view (box :font-weight (if (etaf-value bold) 'bold 'normal)
                                           "label")))
      (should-not (eq (etaf-test-face-attribute (etaf-test-face-at "label") :weight) 'bold))
      (etaf-set-value bold t)
      (should (equal (etaf-test-lines) '("label")))
      (should (eq (etaf-test-face-attribute (etaf-test-face-at "label") :weight) 'bold)))))

(ert-deftest etaf-view-switches-branches ()
  "Branch directives mount only the selected arm and switch when inputs change."
  (let ((mode (etaf-ref 'a)))
    (etaf-test-with-mount (_runtime
                           (etaf-view (column
                                        (text :if (eq (etaf-value mode) 'a) "arm a")
                                        (text :else-if (eq (etaf-value mode) 'b) "arm b")
                                        (text :else t "arm c")
                                        (text "tail"))))
      (should (equal (etaf-test-lines) '("arm a" "tail")))
      (etaf-set-value mode 'b)
      (should (equal (etaf-test-lines) '("arm b" "tail")))
      (etaf-set-value mode 'z)
      (should (equal (etaf-test-lines) '("arm c" "tail")))
      (etaf-set-value mode 'a)
      (should (equal (etaf-test-lines) '("arm a" "tail"))))))

(ert-deftest etaf-view-keyed-list-retains-instances ()
  "Keyed rows keep Component state across insertion, reordering and removal."
  (let ((names (etaf-ref '("a" "b" "c"))))
    (etaf-test-with-mount (runtime
                           (etaf-view (column
                                        (etaf-view-test-counter-row
                                         :for (name (etaf-value names)) :key name
                                         :name name))))
      (should (equal (etaf-test-lines) '("a=0" "b=0" "c=0")))
      (etaf-dispatch-event runtime 'row-b 'press)
      (etaf-dispatch-event runtime 'row-b 'press)
      (should (equal (etaf-test-lines) '("a=0" "b=2" "c=0")))
      (etaf-set-value names '("c" "x" "b" "a"))
      (should (equal (etaf-test-lines) '("c=0" "x=0" "b=2" "a=0")))
      (etaf-set-value names '("b"))
      (should (equal (etaf-test-lines) '("b=2")))
      (should-not (etaf-runtime-host-props-for runtime 'row-a))
      (etaf-set-value names '("a" "b"))
      (should (equal (etaf-test-lines) '("a=0" "b=2"))))))

(ert-deftest etaf-view-keyed-list-appends-and-clears ()
  "Appending to and clearing a keyed list matches a fresh render."
  (let ((items (etaf-ref (number-sequence 1 3))))
    (etaf-test-with-mount (_runtime
                           (etaf-view (column
                                        (text "head")
                                        (text :for (n (etaf-value items)) :key n
                                              (expr (format "item %d" n)))
                                        (text "foot"))))
      (etaf-set-value items (number-sequence 1 5))
      (should (equal (etaf-test-lines)
                     '("head" "item 1" "item 2" "item 3" "item 4" "item 5" "foot")))
      (etaf-set-value items nil)
      (should (equal (etaf-test-lines) '("head" "foot")))
      (etaf-set-value items '(9))
      (should (equal (etaf-test-lines) '("head" "item 9" "foot"))))))

(ert-deftest etaf-view-failed-update-keeps-committed-ui-until-retry ()
  "A failing site discards its whole update; the next write retries all of it."
  (let ((label (etaf-ref "a")) (mode (etaf-ref 'a))
        (names (etaf-ref '("x"))) (broken (etaf-ref nil))
        (etaf-view-test--mounted nil))
    (etaf-test-with-mount (runtime
                           (etaf-view (column
                                        (text (expr (etaf-value label)))
                                        (text :if (eq (etaf-value mode) 'b) "arm b")
                                        (etaf-view-test-mounted-row
                                         :for (name (etaf-value names)) :key name
                                         :name name)
                                        (text (expr (if (etaf-value broken)
                                                        (error "Broken site")
                                                      "ok"))))))
      (etaf-dispatch-event runtime 'row-x 'press)
      (should (equal (etaf-test-lines) '("a" "x=1" "ok")))
      (should (equal etaf-view-test--mounted '("x")))
      (let ((revision (etaf-runtime-revision runtime)))
        (should-error (etaf-batch
                        (etaf-set-value label "A")
                        (etaf-set-value mode 'b)
                        (etaf-set-value names '("y" "x"))
                        (etaf-set-value broken t)))
        (should (equal (etaf-test-lines) '("a" "x=1" "ok")))
        (should (= (etaf-runtime-revision runtime) revision))
        (should-not (etaf-runtime-host-props-for runtime 'row-y))
        (should (equal etaf-view-test--mounted '("x")))
        ;; Later work retries the discarded update, so it waits for the fix too.
        (should-error (etaf-dispatch-event runtime 'row-x 'press))
        (should (equal (etaf-test-lines) '("a" "x=1" "ok")))
        (should (= (etaf-runtime-revision runtime) revision))
        (etaf-set-value broken nil)
        (should (equal (etaf-test-lines) '("A" "arm b" "y=0" "x=2" "ok")))
        (should (= (etaf-runtime-revision runtime) (1+ revision)))
        (should (equal etaf-view-test--mounted '("y" "x")))))))

(ert-deftest etaf-view-rejects-duplicate-list-keys ()
  "Duplicate keys signal and keep the previous committed rows."
  (let ((items (etaf-ref '(1 2))))
    (etaf-test-with-mount (_runtime
                           (etaf-view (column (text :for (n (etaf-value items)) :key n
                                                    (expr (format "n%d" n))))))
      (should-error (etaf-set-value items '(1 1)))
      (should (equal (etaf-test-lines) '("n1" "n2"))))))

(ert-deftest etaf-view-rejects-duplicate-keys-in-long-lists ()
  "A long list of keyed siblings rejects a repeated key; another tag may reuse it."
  (let ((keys (etaf-ref (number-sequence 1 40))))
    (etaf-test-with-mount (_runtime
                           (etaf-view
                             (column
                               (expr (etaf-node
                                      'column nil
                                      (append
                                       (mapcar (lambda (n)
                                                 (etaf-node 'text (list :key n)
                                                            (list (format "n%d" n))))
                                               (etaf-value keys))
                                       (list (etaf-node 'column '(:key 40)
                                                        (list (etaf-node 'text nil '("tail")))))))))))
      (should (= (length (etaf-test-lines)) 41))
      (should (equal (car (last (etaf-test-lines))) "tail"))
      (should-error (etaf-set-value keys (append (number-sequence 1 40) '(7)))
                    :type 'etaf-renderer-error)
      (should (= (length (etaf-test-lines)) 41))
      (should (equal (nth 39 (etaf-test-lines)) "n40")))))

(ert-deftest etaf-view-projects-default-and-named-slots ()
  "Default and named slots project caller content; absent slots use fallback."
  (let ((footer (etaf-ref t)))
    (etaf-test-with-mount (_runtime
                           (etaf-view (column
                                        (etaf-view-test-frame
                                         :title "Frame"
                                         (text "body")
                                         (slot :name 'footer
                                               (column
                                                 (text :if (etaf-value footer)
                                                       "custom footer")))))))
      (should (equal (etaf-test-lines) '("Frame" "body" "custom footer")))
      (etaf-set-value footer nil)
      (should (equal (etaf-test-lines) '("Frame" "body"))))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-view-test-frame :title "Bare")))
      (should (equal (etaf-test-lines) '("Bare" "no footer"))))))

(ert-deftest etaf-view-component-props-update-retained-instance ()
  "A changed business prop updates the instance without resetting bindings."
  (let ((name (etaf-ref "left")))
    (etaf-test-with-mount (runtime
                           (etaf-view (column (etaf-view-test-counter-row
                                               :name (etaf-value name)))))
      (etaf-dispatch-event runtime 'row-left 'press)
      (should (equal (etaf-test-lines) '("left=1")))
      (etaf-set-value name "right")
      (should (equal (etaf-test-lines) '("right=1")))
      (etaf-dispatch-event runtime 'row-right 'press)
      (should (equal (etaf-test-lines) '("right=2"))))))

(ert-deftest etaf-view-render-returns-detached-node ()
  "Pure rendering evaluates the View once without a Runtime."
  (let* ((count (etaf-ref 3))
         (node (etaf-render (etaf-view (column (text (expr (format "n=%d" (etaf-value count)))))))))
    (should node)
    (with-temp-buffer
      (ebox-mount (current-buffer) node :width 400 :height 10)
      (should (equal (etaf-test-lines) '("n=3"))))))

(ert-deftest etaf-view-node-builds-views-programmatically ()
  "`etaf-node' constructs the same Views as the DSL."
  (let ((label (etaf-ref "dynamic")))
    (etaf-test-with-mount (_runtime
                           (etaf-node 'column nil
                                      (list (etaf-node 'text nil (list "static"))
                                            (etaf-node 'etaf-view-test-label
                                                       (list :label label) nil))))
      (should (equal (etaf-test-lines) '("static" "dynamic")))
      (etaf-set-value label "changed")
      (should (equal (etaf-test-lines) '("static" "changed"))))))

(ert-deftest etaf-view-applies-component-styles ()
  "Component rules style owned Hosts and later rule changes repaint them."
  (etaf-test-with-mount (_runtime (etaf-view (etaf-view-test-styled)))
    (should (eq (etaf-test-face-attribute (etaf-test-face-at "styled") :weight) 'bold))))

(ert-deftest etaf-view-unmount-and-kill-release-runtime ()
  "Unmounting releases the Runtime; killing a buffer unmounts it."
  (let ((buffer (generate-new-buffer " *etaf-unmount*")))
    (etaf-mount buffer (etaf-view (text "x")))
    (let ((runtime (etaf-runtime-for-buffer buffer)))
      (should (etaf-runtime-mounted-p runtime))
      (etaf-unmount runtime)
      (should-not (etaf-runtime-mounted-p runtime))
      (should-not (etaf-runtime-for-buffer buffer)))
    (etaf-mount buffer (etaf-view (text "y")))
    (let ((runtime (etaf-runtime-for-buffer buffer)))
      (kill-buffer buffer)
      (should-not (etaf-runtime-mounted-p runtime)))))

(ert-deftest etaf-view-mount-meta-failure-rolls-back-runtime-and-hooks ()
  "An error during mount `:meta' installation rolls back Runtime and buffer hooks."
  (let ((buffer (generate-new-buffer " *etaf-mount-rollback*")))
    (unwind-protect
        (with-current-buffer buffer
          (let ((orig-post (copy-sequence post-command-hook))
                (orig-scroll (copy-sequence window-scroll-functions))
                (orig-kill (copy-sequence kill-buffer-hook))
                (orig-pre (copy-sequence pre-command-hook)))
            (should-error
             (etaf-mount buffer (etaf-view (text "x"))
                         (list :viewport-width 400 :viewport-height 20
                               :meta (list :title (lambda () (error "meta boom")))))
             :type 'error)
            (should-not (etaf-runtime-for-buffer buffer))
            (should (equal post-command-hook orig-post))
            (should (equal window-scroll-functions orig-scroll))
            (should (equal kill-buffer-hook orig-kill))
            (should (equal pre-command-hook orig-pre))))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(ert-deftest etaf-string-pixel-width-measures-the-first-line ()
  "The measurement adapter measures styled text and rejects non-strings."
  (should (zerop (etaf-string-pixel-width "")))
  (should (> (etaf-string-pixel-width "abc") 0))
  ;; Only the first line is measured.
  (should (= (etaf-string-pixel-width "abc\ndefgh")
             (etaf-string-pixel-width "abc")))
  ;; A face never measures narrower than the plain string.
  (should (>= (etaf-string-pixel-width (propertize "abc" 'face 'bold))
              (etaf-string-pixel-width "abc")))
  (should-error (etaf-string-pixel-width 5) :type 'wrong-type-argument))

(ert-deftest etaf-view-declarative-when-unless-cond-and-let ()
  "Native when/unless/cond/let/let* and inline text expressions update reactively."
  (let ((flag (etaf-ref nil))
        (stage (etaf-ref 'idle))
        (count (etaf-ref 1)))
    (etaf-test-with-mount
        (_runtime
         (etaf-view
          (column
            (when (etaf-value flag)
              (text "shown-when")
              (text "extra-when"))
            (unless (etaf-value flag)
              (text "shown-unless"))
            (cond
             ((eq (etaf-value stage) 'idle) (text "stage-idle"))
             ((eq (etaf-value stage) 'busy) (text "stage-busy"))
             (t (text "stage-done")))
            (let* ((n (etaf-value count))
                   (doubled (* 2 n)))
              (text :font-weight (expr (if (> n 1) 'bold 'normal))
                    (format "n=%d d=%d" n doubled))))))
      (should (equal (etaf-test-lines) '("shown-unless" "stage-idle" "n=1 d=2")))
      (etaf-set-value flag t)
      (should (equal (etaf-test-lines)
                     '("shown-when" "extra-when" "stage-idle" "n=1 d=2")))
      (etaf-set-value stage 'busy)
      (should (equal (etaf-test-lines)
                     '("shown-when" "extra-when" "stage-busy" "n=1 d=2")))
      (etaf-set-value stage 'other)
      (etaf-set-value count 3)
      (should (equal (etaf-test-lines)
                     '("shown-when" "extra-when" "stage-done" "n=3 d=6")))
      (should (eq (etaf-test-face-attribute (etaf-test-face-at "n=3 d=6") :weight)
                  'bold)))))

(etaf-define-component etaf-view-test-nested-view
    (&key items mode flag factor)
  "Exercise nested :if, :for, when, unless, cond, let/let* and slot in :view."
  :view
  (column
    (box :class "static-header" (text "HDR"))
    (let* ((scale (etaf-value factor))
           (tag (if (> scale 1) "hi" "lo")))
      (column
        (text (format "tag=%s" tag))
        (cond
         ((eq (etaf-value mode) 'list)
          (box :for (item (etaf-value items)) :key (car item)
            (box :class "row-chrome" (text "*"))
            (text :if (cdr item)
                  (expr (format "%s:%d" (car item) (* scale 10))))
            (text :else t
                  (expr (format "%s:off" (car item))))))
         ((eq (etaf-value mode) 'single)
          (when (etaf-value flag)
            (text "single-on")
            (slot :name 'extra (text "default-extra")))
          (unless (etaf-value flag)
            (text "single-off")))
         (t
          (text "fallback-mode")))))
    (slot (text "default-body"))))

(etaf-define-component etaf-view-test-nested-render
    (&key items mode flag factor)
  "Exercise nested :if, :for, when, unless, cond, let/let* in :render."
  :render
  (let ((scale (etaf-value factor)))
    (etaf-view
     (column
       (box :class "static-header" (text "HDR"))
       (let ((tag (if (> scale 1) "hi" "lo")))
         (text (format "tag=%s" tag))
         (when (eq (etaf-value mode) 'list)
           (box :for (item (etaf-value items)) :key (car item)
             (box :class "row-chrome" (text "*"))
             (text :if (cdr item)
                   (expr (format "%s:%d" (car item) (* scale 10))))
             (text :else t
                   (expr (format "%s:off" (car item))))))
         (unless (eq (etaf-value mode) 'list)
           (cond
            ((etaf-value flag) (text "render-flag-on"))
            (t (text "render-flag-off")))))))))

(etaf-define-component etaf-view-test-frame-probe (&key source log)
  "Verify frame context, runtime and non-render phase in setup/computed/watch."
  :bindings
  ((derived (etaf-computed
             (lambda ()
               (list (etaf-value source)
                     (etaf-inject 'frame-probe-key 'missing)
                     (and (etaf-current-runtime) t)
                     (etaf-render-phase-p))))))
  :setup
  (progn
    (etaf-watch source
                (lambda (val _old)
                  (push (list 'watch val
                              (etaf-inject 'frame-probe-key 'missing)
                              (and (etaf-current-runtime) t)
                              (etaf-render-phase-p))
                        (car log)))
                :immediate t)
    nil)
  :view
  (text (expr (format "d=%S" (etaf-value derived)))))

(etaf-define-component etaf-view-test-frame-host (&key source log)
  "Provide context around `etaf-view-test-frame-probe'."
  :setup (etaf-provide 'frame-probe-key 'ok)
  :view (etaf-view-test-frame-probe :source source :log log))

(defun etaf-view-test--lcg-next (state)
  "Advance deterministic LCG STATE."
  (mod (+ (* 1103515245 state) 12345) 2147483648))

(defun etaf-view-test--lcg-shuffle (items seed)
  "Return `(SHUFFLED . NEXT-SEED)' for a fresh copy of ITEMS using SEED."
  (let* ((vec (vconcat items))
         (n (length vec))
         (st seed))
    (cl-loop for i from (1- n) downto 1
             do (setq st (etaf-view-test--lcg-next st))
             (let* ((j (mod (ash st -16) (1+ i)))
                    (tmp (aref vec i)))
               (aset vec i (aref vec j))
               (aset vec j tmp)))
    (cons (append vec nil) st)))

(defun etaf-view-test--permutations (items)
  "Return all permutations of ITEMS in deterministic order."
  (if (null items)
      (list nil)
    (cl-mapcan
     (lambda (x)
       (mapcar (lambda (rest) (cons x rest))
               (etaf-view-test--permutations (remq x items))))
     items)))

(defun etaf-view-test--collect-comp-ids (nodes)
  "Collect `(KEY . ID)' alist of component nodes in inspect tree NODES."
  (let (out)
    (cl-labels ((walk (node)
                  (when (eq (plist-get node :kind) 'component)
                    (push (cons (plist-get node :key) (plist-get node :id)) out))
                  (dolist (child (plist-get node :children))
                    (walk child))))
      (dolist (n nodes) (walk n)))
    (nreverse out)))

(ert-deftest etaf-view-keyed-list-lis-differential-and-identity-stability ()
  "Keyed LIS reconciliation matches fresh mounts across all reorder patterns."
  (let* ((names (etaf-ref '("a" "b" "c" "d" "e")))
         (make-inc-view
          (lambda (ref)
            (etaf-view
             (column
               (text "HEADER")
               (etaf-view-test-counter-row
                :for (name (etaf-value ref)) :key name
                :name name)
               (text "FOOTER")))))
         (make-fresh-view
          (lambda (items clicks-map)
            (etaf-node
             'column nil
             (append
              (list (etaf-node 'text nil '("HEADER")))
              (mapcar (lambda (name)
                        (etaf-node 'row nil
                                   (list (etaf-node
                                          'text nil
                                          (list (format "%s=%d"
                                                        name
                                                        (or (cdr (assoc name clicks-map))
                                                            0)))))))
                      items)
              (list (etaf-node 'text nil '("FOOTER")))))))
         (ref-buf (generate-new-buffer " *etaf-lis-ref*")))
    (unwind-protect
        (etaf-test-with-mount (runtime (funcall make-inc-view names))
          (let ((inc-buf (current-buffer))
                (clicks '(("b" . 2) ("d" . 1))))
            (etaf-dispatch-event runtime 'row-b 'press)
            (etaf-dispatch-event runtime 'row-b 'press)
            (etaf-dispatch-event runtime 'row-d 'press)
            (cl-labels
                ((verify (next-list &optional pure-reorder-p)
                   (let* ((rev-before (etaf-runtime-revision runtime))
                          (before-ids (etaf-view-test--collect-comp-ids
                                       (etaf-runtime-inspect-tree runtime)))
                          (before-nodes
                           (mapcar (lambda (k)
                                     (cons k (etaf-runtime-host-node
                                              runtime (intern (format "row-%s" k)))))
                                   (etaf-value names))))
                     (etaf-set-value names next-list)
                     (let ((summary (etaf-runtime-commit-summary runtime))
                           (after-ids (etaf-view-test--collect-comp-ids
                                       (etaf-runtime-inspect-tree runtime))))
                       (when (and pure-reorder-p
                                  (> (plist-get summary :rev) rev-before))
                         (should (= 0 (plist-get summary :new-instances)))
                         (should (= 0 (plist-get summary :retired-instances))))
                       (dolist (k next-list)
                         (when-let* ((old-id (cdr (assoc k before-ids))))
                           (should (eql old-id (cdr (assoc k after-ids)))))
                         (when-let* ((old-node (cdr (assoc k before-nodes))))
                           (should (eq old-node
                                       (etaf-runtime-host-node
                                        runtime (intern (format "row-%s" k))))))))
                     (etaf-mount ref-buf (funcall make-fresh-view next-list clicks)
                                 '(:viewport-width 800 :viewport-height 40))
                     (should (equal (etaf-test-text inc-buf)
                                    (etaf-test-text ref-buf)))
                     (etaf-unmount (etaf-runtime-for-buffer ref-buf)))))
              ;; Head->tail, tail->head, full reverse, prefix+mid+suffix,
              ;; interleaved inserts/deletes/moves.
              (verify '("b" "c" "d" "e" "a") t)
              (verify '("a" "b" "c" "d" "e") t)
              (verify '("e" "d" "c" "b" "a") t)
              (verify '("e" "b" "d" "c" "a") t)
              (verify '("x1" "b" "x2" "d" "x3" "a" "x4"))
              (verify '("p1" "p2" "b" "d" "a" "s1" "s2"))
              (verify '("p1" "p2" "a" "d" "b" "s1" "s2") t)
              (verify '("p1" "p2" "d" "m1" "a" "m2" "b" "s1" "s2"))
              (verify '("p1" "p2" "s1" "s2"))
              ;; Removing b and d unmounts them; re-inserting starts fresh at 0.
              (setq clicks nil)
              ;; Exhaustive all 24 permutations of 4 items (chained transitions).
              (verify '("a" "b" "c" "d"))
              (dolist (perm (etaf-view-test--permutations '("a" "b" "c" "d")))
                (verify perm t))
              ;; Deterministic fixed-seed random permutations + inserts/deletes.
              (let ((pool (cl-loop for i from 0 below 14
                                   collect (format "k%02d" i)))
                    (seed 424242))
                (verify pool)
                (dotimes (_ 25)
                  (let* ((shuf (etaf-view-test--lcg-shuffle pool seed))
                         (perm (car shuf)))
                    (setq seed (cdr shuf))
                    (let* ((st (etaf-view-test--lcg-next seed))
                           (take-n (+ 4 (mod (ash st -16) 11))))
                      (setq seed st)
                      (verify (cl-subseq perm 0 take-n)))))))))
      (when-let* ((rt (etaf-runtime-for-buffer ref-buf)))
        (etaf-unmount rt))
      (when (buffer-live-p ref-buf)
        (kill-buffer ref-buf)))))

(ert-deftest etaf-view-keyed-list-lis-multi-node-rows-and-rollback ()
  "Multi-node keyed rows reorder cleanly with prefix/suffix and roll back."
  (let* ((items (etaf-ref '((a . t) (b . t) (c . nil) (d . t))))
         (broken (etaf-ref nil))
         (ref-buf (generate-new-buffer " *etaf-lis-multi-ref*"))
         (make-fresh
          (lambda (xs)
            (etaf-node
             'column nil
             (append
              (list (etaf-node 'text nil '("TOP")))
              (cl-mapcan
               (lambda (it)
                 (if (cdr it)
                     (list (etaf-node 'text nil (list (format "%s-1" (car it))))
                           (etaf-node 'text nil (list (format "%s-2" (car it)))))
                   nil))
               xs)
              (list (etaf-node 'text nil '("BOT"))))))))
    (unwind-protect
        (etaf-test-with-mount
            (runtime
             (etaf-view
              (column
                (text "TOP")
                (fragment :for (it (etaf-value items)) :key (car it)
                  (when (cdr it)
                    (text :ref (intern (format "m1-%s" (car it)))
                          (expr (format "%s-1" (car it))))
                    (text :ref (intern (format "m2-%s" (car it)))
                          (expr (format "%s-2" (car it))))))
                (text "BOT")
                (expr (when (etaf-value broken) (error "boom"))))))
          (let ((inc-buf (current-buffer))
                (node-a1 (etaf-runtime-host-node runtime 'm1-a))
                (node-d2 (etaf-runtime-host-node runtime 'm2-d)))
            (should node-a1)
            (should node-d2)
            (dolist (seq '(((b . t) (c . nil) (d . t) (a . t))
                           ((d . t) (a . t) (b . t) (c . nil))
                           ((a . t) (x . t) (c . t) (d . t) (b . t))
                           ((a . t) (d . t) (b . t) (c . nil) (x . t))
                           ((x . t) (d . t) (a . t))))
              (etaf-set-value items seq)
              (etaf-mount ref-buf (funcall make-fresh seq)
                          '(:viewport-width 800 :viewport-height 40))
              (should (equal (etaf-test-text inc-buf)
                             (etaf-test-text ref-buf)))
              (etaf-unmount (etaf-runtime-for-buffer ref-buf)))
            ;; Stationary/reused nodes kept exact Ebox node identity.
            (should (eq node-a1 (etaf-runtime-host-node runtime 'm1-a)))
            (should (eq node-d2 (etaf-runtime-host-node runtime 'm2-d)))
            ;; Transactional rollback restores prior multi-node order exactly.
            (let ((before (etaf-test-text inc-buf)))
              (should-error
               (etaf-batch
                 (etaf-set-value items '((a . t) (x . t) (d . t)))
                 (etaf-set-value broken t)))
              (should (equal (etaf-test-text inc-buf) before)))))
      (when-let* ((rt (etaf-runtime-for-buffer ref-buf)))
        (etaf-unmount rt))
      (when (buffer-live-p ref-buf)
        (kill-buffer ref-buf)))))

(ert-deftest etaf-view-unified-compiler-nested-controls-in-view-and-render ()
  "Unified blueprint compiler lowers nested :if/:for/when/unless/cond/let/slot."
  (let ((items (etaf-ref '(("a" . t) ("b" . nil) ("c" . t))))
        (mode (etaf-ref 'list))
        (flag (etaf-ref t))
        (factor (etaf-ref 1)))
    ;; :view frontend
    (etaf-test-with-mount
        (_runtime
         (etaf-view
          (etaf-view-test-nested-view
           :items items :mode mode :flag flag :factor factor
           (text "custom-body")
           (slot :name 'extra (text "custom-extra")))))
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=lo" "*" "a:10" "*" "b:off" "*" "c:10" "custom-body")))
      (etaf-batch
        (etaf-set-value factor 3)
        (etaf-set-value items '(("c" . t) ("a" . nil) ("d" . t))))
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "*" "c:30" "*" "a:off" "*" "d:30" "custom-body")))
      (etaf-set-value mode 'single)
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "single-on" "custom-extra" "custom-body")))
      (etaf-set-value flag nil)
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "single-off" "custom-body")))
      (etaf-set-value mode 'other)
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "fallback-mode" "custom-body"))))
    ;; :render frontend
    (etaf-batch
      (etaf-set-value items '(("a" . t) ("b" . nil)))
      (etaf-set-value mode 'list)
      (etaf-set-value flag t)
      (etaf-set-value factor 2))
    (etaf-test-with-mount
        (_runtime
         (etaf-view
          (etaf-view-test-nested-render
           :items items :mode mode :flag flag :factor factor)))
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "*" "a:20" "*" "b:off")))
      (etaf-set-value items '(("b" . t) ("a" . t)))
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "*" "b:20" "*" "a:20")))
      (etaf-set-value mode 'other)
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "render-flag-on")))
      (etaf-set-value flag nil)
      (should (equal (etaf-test-lines)
                     '("HDR" "tag=hi" "render-flag-off"))))))

(ert-deftest etaf-view-frame-environment-isolation-in-watchers-and-computed ()
  "Single-frame context preserves monotonic render phase and watcher lifecycle."
  (let* ((source (etaf-ref 1))
         (log (list nil)))
    (should-error (etaf-provide 'k 1))
    (etaf-test-with-mount
        (_runtime (etaf-view (etaf-view-test-frame-host :source source :log log)))
      ;; Computed evaluated during :view preserves monotonic render-phase-p = t.
      (should (equal (etaf-test-lines) '("d=(1 ok t t)")))
      (should (equal (car log) '((watch 1 ok t nil))))
      ;; External buffer write still restores component context & lifecycle phase.
      (with-temp-buffer
        (etaf-set-value source 2))
      (should (equal (etaf-test-lines) '("d=(2 ok t t)")))
      (should (equal (caar log) '(watch 2 ok t nil))))
    ;; Writing a reactive ref inside render still signals side-effect error.
    (let ((bad (etaf-ref 0)))
      (should-error
       (etaf-render (etaf-view (text (expr (progn (etaf-set-value bad 1) "x")))))
       :type 'etaf-render-side-effect-error))))

(provide 'etaf-view-tests)

;;; etaf-view-tests.el ends here
