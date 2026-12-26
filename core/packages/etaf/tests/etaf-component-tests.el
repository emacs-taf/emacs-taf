;;; etaf-component-tests.el --- Component lifecycle and composition -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Code:

(require 'etaf-test-support)
(require 'bytecomp)

(defvar etaf-component-test-log nil
  "Lifecycle events recorded by the test Components.")

(etaf-define-component etaf-component-test-leaf (&key name)
  "Record NAME's lifecycle."
  :setup
  (progn
    (push (list 'setup name) etaf-component-test-log)
    (etaf-on-mounted (lambda () (push (list 'mounted name) etaf-component-test-log)))
    (etaf-on-updated (lambda () (push (list 'updated name) etaf-component-test-log)))
    (etaf-on-unmounted (lambda () (push (list 'unmounted name) etaf-component-test-log)))
    nil)
  :view (text (expr (format "leaf %s" name))))

(etaf-define-component etaf-component-test-parent (&key show)
  "Render a leaf while SHOW is non-nil."
  :setup (progn
           (etaf-on-mounted (lambda () (push '(mounted parent) etaf-component-test-log)))
           nil)
  :view
  (column
    (etaf-component-test-leaf :if (etaf-value show) :name 'child)
    (text "parent")))

(etaf-define-component etaf-component-test-tracked (&key value)
  "Derive a computed from tracked prop VALUE."
  :bindings ((doubled (let ((input (etaf-prop 'value)))
                        (etaf-computed (lambda () (* 2 (etaf-value input))))))
             (setups (etaf-ref 0)))
  :setup (etaf-update-value setups #'1+)
  :view (text (expr (format "%d doubled %d setup %d"
                            value (etaf-value doubled) (etaf-value setups)))))

(etaf-define-component etaf-component-test-validated (&key count)
  "Accept only integer COUNT."
  :validate (etaf-check-prop :count count (integerp count) "an integer")
  :view (text (expr (format "count %d" count))))

(etaf-define-component etaf-component-test-render (&key items)
  "Render ITEMS with the ordinary Elisp frontend."
  :render
  (etaf-view (column (text :for (item items) :key item (expr (format "* %s" item))))))

(etaf-define-component etaf-component-test-stateful ()
  "Expose setup state through `etaf-state'."
  :setup (list :greeting "hello")
  :view (text (expr (plist-get (etaf-state) :greeting))))

(etaf-define-component etaf-component-test-provider (&key value)
  "Provide VALUE to descendants."
  :setup (etaf-provide 'etaf-component-test-key value)
  :view (column (etaf-component-test-consumer) (slot)))

(etaf-define-component etaf-component-test-consumer ()
  "Show the injected value."
  :bindings ((value (etaf-inject 'etaf-component-test-key "missing")))
  :view (text (expr (format "injected %s"
                            (if (etaf-ref-p value) (etaf-value value) value)))))

(etaf-define-component etaf-component-test-watcher (&key source seen)
  "Record SOURCE, the injected Context and the Runtime into the cons SEEN."
  :setup
  (progn
    (etaf-watch-effect
     (lambda ()
       (setcar seen (list (etaf-value source)
                          (etaf-inject 'etaf-component-test-key "missing")
                          (and (etaf-current-runtime) t)))))
    nil)
  :view (text "watcher"))

(etaf-define-component etaf-component-test-watcher-provider (&key source seen)
  "Provide a context key around a child that watches SOURCE."
  :setup (etaf-provide 'etaf-component-test-key "provided")
  :view (etaf-component-test-watcher :source source :seen seen))

(etaf-define-component etaf-component-test-watch-source (&key source seen)
  "Record SOURCE through a two-argument `etaf-watch' callback into SEEN."
  :setup
  (progn
    (etaf-watch source
                (lambda (new _old)
                  (setcar seen (list new
                                     (etaf-inject 'etaf-component-test-key "missing")
                                     (and (etaf-current-runtime) t))))
                :immediate t)
    nil)
  :view (text "watcher"))

(etaf-define-component etaf-component-test-watch-provider (&key source seen)
  "Provide a context key around a child that watches SOURCE."
  :setup (etaf-provide 'etaf-component-test-key "provided")
  :view (etaf-component-test-watch-source :source source :seen seen))

(etaf-define-component etaf-component-test-computed-watcher (&key source seen)
  "Record SOURCE through a computed binding into SEEN."
  :bindings ((derived (etaf-computed
                       (lambda ()
                         (list (etaf-value source)
                               (etaf-inject 'etaf-component-test-key "missing")
                               (and (etaf-current-runtime) t)))
                       :test #'equal)))
  :setup
  (progn
    (etaf-watch derived (lambda (new _old) (setcar seen new)) :immediate t)
    nil)
  :view (text "computed watcher"))

(etaf-define-component etaf-component-test-computed-provider (&key source seen)
  "Provide a context key around a child that computes over SOURCE."
  :setup (etaf-provide 'etaf-component-test-key "provided")
  :view (etaf-component-test-computed-watcher :source source :seen seen))

(etaf-define-component etaf-component-test-themed ()
  "Paint with a theme token."
  :view (column (box :class "swatch" "swatch"))
  :styles ((".swatch" :color (etaf-theme-token :accent "#000000"))))

(etaf-define-component etaf-component-test-theme-root (&key theme)
  "Provide THEME to a themed child."
  :setup (etaf-theme-provide theme)
  :view (column (etaf-component-test-themed)))

(etaf-define-component etaf-component-test-mode (&key override)
  "Render the mode resolved for an OVERRIDE ref."
  :bindings ((mode (etaf-appearance-mode override)))
  :view (expr (format "mode:%s" (etaf-value mode))))

(etaf-define-component etaf-component-test-mode-host (&key appearance override)
  "Provide APPEARANCE to a mode reader with OVERRIDE."
  :setup (etaf-appearance-provide appearance)
  :view (column (etaf-component-test-mode :override override)))

(etaf-define-component etaf-component-test-appearance-root (&key appearance)
  "Provide APPEARANCE and render what a child reads."
  :setup (etaf-appearance-provide appearance)
  :view (column (expr (format "appearance:%s" (etaf-appearance)))))

(etaf-define-component etaf-component-test-hover-themed ()
  "Hover with a Theme token nested in a :hover-style plist."
  :view (column (box :ref 'hoverer :class "hoverer"
                     :hover-style (list :background-color
                                        (etaf-theme-token :tint "#DCE7FA"))
                     "hover")))

(etaf-define-component etaf-component-test-hover-root (&key theme)
  "Provide THEME to a hover token child."
  :setup (etaf-theme-provide theme)
  :view (column (etaf-component-test-hover-themed)))

(etaf-define-component etaf-component-test-local (&key on-ref)
  "Expose a local Host reference to ON-REF."
  :bindings ((target (etaf-local-ref 'target)))
  :setup (funcall on-ref target)
  :view (column (box :ref target :tab-index 0 "target")))

(etaf-define-component etaf-component-test-optional (&key mode)
  "Return nil, one View or a fragment depending on MODE."
  :bindings ((stamp (etaf-ref (random))))
  :render
  (pcase (etaf-value mode)
    ('none nil)
    ('one (etaf-view (text (expr (format "one %s" (numberp (etaf-value stamp)))))))
    (_ (etaf-view (fragment (text "first") (text "second"))))))

(ert-deftest etaf-component-lifecycle-hooks-run-in-order ()
  "Mounted hooks run children first; branch removal runs unmounted hooks."
  (setq etaf-component-test-log nil)
  (let ((show (etaf-ref t)))
    (etaf-test-with-mount (runtime (etaf-view (etaf-component-test-parent :show show)))
      (should (equal (reverse etaf-component-test-log)
                     '((setup child) (mounted child) (mounted parent))))
      (setq etaf-component-test-log nil)
      (etaf-set-value show nil)
      (should (equal (etaf-test-lines) '("parent")))
      (should (member '(unmounted child) etaf-component-test-log))
      (setq etaf-component-test-log nil)
      (etaf-set-value show t)
      (should (equal (etaf-test-lines) '("leaf child" "parent")))
      (should (equal (reverse etaf-component-test-log) '((setup child) (mounted child))))
      (setq etaf-component-test-log nil)
      (etaf-unmount runtime)
      (should (member '(unmounted child) etaf-component-test-log)))))

(ert-deftest etaf-component-tracked-props-update-without-setup ()
  "`etaf-prop' tracks inputs while setup and bindings run once."
  (let ((value (etaf-ref 2)))
    (etaf-test-with-mount (_runtime (etaf-view (column (etaf-component-test-tracked
                                                        :value (etaf-value value)))))
      (should (equal (etaf-test-lines) '("2 doubled 4 setup 1")))
      (etaf-set-value value 5)
      (should (equal (etaf-test-lines) '("5 doubled 10 setup 1"))))))

(ert-deftest etaf-component-validation-rejects-invalid-input ()
  "Invalid props signal and keep the last accepted render."
  (let ((count (etaf-ref 1)))
    (should-error (etaf-render (etaf-view (etaf-component-test-validated :count "x"))))
    (etaf-test-with-mount (_runtime (etaf-view (column (etaf-component-test-validated
                                                        :count (etaf-value count)))))
      (should (equal (etaf-test-lines) '("count 1")))
      (should-error (etaf-set-value count 'bad))
      (should (equal (etaf-test-lines) '("count 1")))
      (etaf-set-value count 3)
      (should (equal (etaf-test-lines) '("count 3"))))))

(ert-deftest etaf-component-render-frontend-and-state ()
  "`:render' returns ordinary Views and setup state is readable."
  (let ((items (etaf-ref '(a b))))
    (etaf-test-with-mount (_runtime (etaf-view (column (etaf-component-test-render
                                                        :items (etaf-value items))
                                                       (etaf-component-test-stateful))))
      (should (equal (etaf-test-lines) '("* a" "* b" "hello")))
      (etaf-set-value items '(b c))
      (should (equal (etaf-test-lines) '("* b" "* c" "hello"))))))

(ert-deftest etaf-component-context-reaches-descendants ()
  "Provided values reach rendered descendants; slot content keeps caller Context."
  (let ((value (etaf-ref "one")))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-component-test-provider
                                                :value value
                                                (etaf-component-test-consumer))))
      (should (equal (etaf-test-lines) '("injected one" "injected missing")))
      (etaf-set-value value "two")
      (should (equal (etaf-test-lines) '("injected two" "injected missing")))))
  (etaf-test-with-mount (_runtime (etaf-view (column (etaf-component-test-consumer))))
    (should (equal (etaf-test-lines) '("injected missing")))))

(ert-deftest etaf-component-watcher-keeps-its-environment-on-rerun ()
  "A Component watcher keeps Context and Runtime on later reactive runs."
  (let* ((source (etaf-ref 1))
         (seen (cons nil nil)))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-component-test-watcher-provider
                                                :source source :seen seen)))
      (should (equal (car seen) (list 1 "provided" t)))
      (etaf-set-value source 2)
      (should (equal (car seen) (list 2 "provided" t))))))

(ert-deftest etaf-component-watch-callback-keeps-its-environment ()
  "A two-argument `etaf-watch' callback keeps its environment when it reruns."
  (let* ((source (etaf-ref 1))
         (seen (cons nil nil)))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-component-test-watch-provider
                                                :source source :seen seen)))
      (should (equal (car seen) (list 1 "provided" t)))
      (etaf-set-value source 2)
      (should (equal (car seen) (list 2 "provided" t))))))

(ert-deftest etaf-component-computed-keeps-its-environment-on-rerun ()
  "A computed keeps Context and Runtime when it refreshes outside rendering."
  (let* ((source (etaf-ref 1))
         (seen (cons nil nil)))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-component-test-computed-provider
                                                :source source :seen seen)))
      (should (equal (car seen) (list 1 "provided" t)))
      ;; Refresh from a buffer without a Runtime, outside the Component
      ;; render that created the computed.
      (with-temp-buffer (etaf-set-value source 2))
      (should (equal (car seen) (list 2 "provided" t))))))

(ert-deftest etaf-component-theme-tokens-follow-provided-theme ()
  "Theme tokens in Component rules resolve from the provided Theme."
  (let ((theme (etaf-ref '(:accent "#FF0000"))))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-component-test-theme-root :theme theme)))
      (should (equal (etaf-test-face-attribute (etaf-test-face-at "swatch") :foreground)
                     "#FF0000"))
      (etaf-set-value theme '(:accent "#00FF00"))
      (should (equal (etaf-test-face-attribute (etaf-test-face-at "swatch") :foreground)
                     "#00FF00")))))

(ert-deftest etaf-component-appearance-follows-a-provided-ref ()
  "A Component reads the host appearance and re-renders when it switches."
  (let ((appearance (etaf-ref 'dark)))
    (etaf-test-with-mount (_runtime (etaf-view (etaf-component-test-appearance-root
                                                :appearance appearance)))
      (should (string-match-p "appearance:dark"
                              (buffer-substring-no-properties (point-min) (point-max))))
      (etaf-set-value appearance 'light)
      (should (string-match-p "appearance:light"
                              (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest etaf-component-mode-follows-the-host-unless-overridden ()
  "The resolved mode follows the host appearance and an override wins."
  (let ((appearance (etaf-ref 'dark))
        (override (etaf-ref nil)))
    (etaf-test-with-mount (_runtime
                           (etaf-view (etaf-component-test-mode-host
                                       :appearance appearance :override override)))
      (should (string-match-p "mode:dark"
                              (buffer-substring-no-properties (point-min) (point-max))))
      (etaf-set-value appearance 'light)
      (should (string-match-p "mode:light"
                              (buffer-substring-no-properties (point-min) (point-max))))
      (etaf-set-value override 'dark)
      (should (string-match-p "mode:dark"
                              (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest etaf-theme-mode-re-derives-after-a-theme-switch ()
  "A Theme computed that follows the frame re-derives once per switch.
An application palette used to keep the mode the frame had when it was first
read, so a desktop or a game that followed the Emacs theme stayed on the old
palette after switching."
  (let* ((original (frame-parameter nil 'background-mode))
         (calls 0)
         (mode (etaf-computed (lambda () (cl-incf calls) (etaf-theme-current-mode)))))
    (unwind-protect
        (progn
          (set-frame-parameter nil 'background-mode 'light)
          (should (eq 'light (etaf-value mode)))
          (should (= 1 calls))
          ;; A second read is served from the cache.
          (should (eq 'light (etaf-value mode)))
          (should (= 1 calls))
          (set-frame-parameter nil 'background-mode 'dark)
          (run-hooks 'enable-theme-functions)
          (sleep-for 0.05)
          (should (eq 'dark (etaf-value mode)))
          ;; One switch reaches the consumer once, not once per step.
          (should (= 2 calls)))
      (set-frame-parameter nil 'background-mode original)
      (run-hooks 'enable-theme-functions)
      (sleep-for 0.05))))

(ert-deftest etaf-component-rejects-an-invalid-appearance ()
  "Only light, dark, a ref or a computed is an appearance."
  (let ((error (should-error (etaf-appearance-provide 'sepia)
                             :type 'etaf-context-error)))
    (should (string-match-p "Appearance" (error-message-string error)))))

(etaf-define-component etaf-component-test-surface-declarer (&key standalone-log)
  "Declare the content surface on the nearest host."
  :bindings ((theme (etaf-ref (list :ui-bg "#101010" :ui-mode 'dark)))
             (mode (etaf-ref 'dark)))
  :setup (let ((surface (etaf-surface-host)))
           (if surface
               (etaf-surface-declare surface :theme theme :mode mode
                                     :modes '((light . "L") (dark . "D")))
             (when standalone-log
               (setcar standalone-log 'standalone))))
  :view (text (expr (format "mode:%s" (etaf-value mode)))))

(etaf-define-component etaf-component-test-surface-host (&key surface)
  "Provide SURFACE to a declarer below."
  :setup (etaf-surface-provide surface)
  :view (etaf-component-test-surface-declarer))

(ert-deftest etaf-surface-host-adopts-what-the-content-declares ()
  "A host reads the surface a mounted content declared.
The host does not guess: Theme, mode cell and mode labels are the content's,
so its chrome and the content's palette stay one state."
  (let ((surface (etaf-surface-create)))
    (etaf-test-with-mount (_runtime
                           (etaf-view (etaf-component-test-surface-host
                                       :surface surface)))
      (should (equal '(:ui-bg "#101010" :ui-mode dark)
                     (etaf-value (etaf-surface-theme surface))))
      (should (eq 'dark (etaf-value (etaf-surface-mode surface))))
      (should (equal '((light . "L") (dark . "D"))
                     (etaf-surface-modes surface)))
      ;; The host's own switch writes the cell the content reads.
      (etaf-set-value (etaf-surface-mode surface) 'light)
      (should (string-match-p
               "mode:light"
               (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest etaf-surface-declaration-needs-a-host ()
  "Without a host the content declares nothing and keeps painting itself."
  (let ((log (list nil)))
    (etaf-test-with-mount (_runtime
                           (etaf-view (etaf-component-test-surface-declarer
                                       :standalone-log log)))
      (should (equal '(standalone) log))
      (should (string-match-p
               "mode:dark"
               (buffer-substring-no-properties (point-min) (point-max)))))))

(ert-deftest etaf-surface-declare-rejects-values-it-cannot-frame ()
  "A surface declaration accepts only reactive Theme and mode sources."
  (let ((surface (etaf-surface-create)))
    (should-error (etaf-surface-provide 'surface) :type 'etaf-context-error)
    (should-error (etaf-surface-declare surface :theme '(:ui-bg "#000000"))
                  :type 'etaf-context-error)
    (should-error (etaf-surface-declare surface :mode 'dark)
                  :type 'etaf-context-error)
    (should-error (etaf-surface-declare surface :modes '((light)))
                  :type 'etaf-context-error)
    (should-error (etaf-surface-declare surface :modes '((light . 1)))
                  :type 'etaf-context-error)))

(ert-deftest etaf-component-hover-style-token-resolves-from-provided-theme ()
  "A token inside :hover-style resolves to the provided Theme colour.
Ebox turns the plist into a native mouse face; an unresolved token is an
invalid face attribute and the hover paint is lost."
  (let ((theme (etaf-ref '(:tint "#FF0000"))))
    (etaf-test-with-mount (runtime (etaf-view (etaf-component-test-hover-root :theme theme)))
      (should (equal (plist-get (plist-get (etaf-runtime-host-props-for runtime 'hoverer)
                                           :hover-style)
                                :background-color)
                     "#FF0000"))
      (save-excursion
        (goto-char (point-min))
        (should (search-forward "hover" nil t))
        (should (equal (plist-get (get-text-property (match-beginning 0) 'mouse-face)
                                  :background)
                       "#FF0000")))
      (etaf-set-value theme '(:tint "#00FF00"))
      (should (equal (plist-get (plist-get (etaf-runtime-host-props-for runtime 'hoverer)
                                           :hover-style)
                                :background-color)
                     "#00FF00")))))

(ert-deftest etaf-component-local-ref-resolves-committed-host ()
  "A local Host reference supports focus and position queries."
  (let (target)
    (etaf-test-with-mount (runtime (etaf-view (etaf-component-test-local
                                               :on-ref (lambda (ref) (setq target ref)))))
      (should target)
      (should (integerp (etaf-host-ref-position runtime target)))
      (etaf-focus runtime target)
      (should (equal (etaf-focused-host-ref runtime) target)))))

(ert-deftest etaf-component-output-shape-changes-keep-bindings ()
  "Output may switch between nil, one View and a fragment."
  (let ((mode (etaf-ref 'one)))
    (etaf-test-with-mount (_runtime (etaf-view (column (text "a")
                                                       (etaf-component-test-optional :mode mode)
                                                       (text "z"))))
      (should (equal (etaf-test-lines) '("a" "one t" "z")))
      (etaf-set-value mode 'none)
      (should (equal (etaf-test-lines) '("a" "z")))
      (etaf-set-value mode 'many)
      (should (equal (etaf-test-lines) '("a" "first" "second" "z")))
      (etaf-set-value mode 'one)
      (should (equal (etaf-test-lines) '("a" "one t" "z"))))))

(defvar etaf-component-test-rows-rendered nil
  "Labels rendered by the keyed-row test Components since the last reset.")

(etaf-define-component etaf-component-test-keyed-row (&key label)
  "Record that this row rendered LABEL, then show it."
  :render
  (progn
    (push label etaf-component-test-rows-rendered)
    (etaf-view (text (expr label)))))

(etaf-define-component etaf-component-test-keyed-rows (&key labels)
  "Render LABELS, a reactive source, as one keyed row Component each.
A row's key is its own label, so a row keeps its instance while the label
stays in the list and only a changed or added row renders."
  :render
  (etaf-node 'column nil
             (mapcar (lambda (label)
                       (etaf-node 'etaf-component-test-keyed-row
                                  (list :key label :label label)
                                  nil))
                     (etaf-value labels))))

(ert-deftest etaf-component-keyed-rows-repaint-one-row ()
  "A keyed list of Components re-renders only the row whose label changed.
The list Component re-renders whenever its input source changes; the row
instances are retained by key, so editing one row publishes that row's lines
and leaves the other instances, and their Hosts, alone.  A document preview
builds its per-block repaint on this boundary."
  (let ((labels (etaf-ref '("alpha" "beta" "gamma"))))
    (etaf-test-with-mount (runtime (etaf-view (etaf-component-test-keyed-rows
                                               :labels labels)))
      (should (equal '("alpha" "beta" "gamma") (etaf-test-lines)))
      ;; Every row rendered once at mount.
      (should (equal '("gamma" "beta" "alpha") etaf-component-test-rows-rendered))
      ;; Replacing the collection with an equal one changes no row.
      (setq etaf-component-test-rows-rendered nil)
      (etaf-set-value labels (list "alpha" "beta" "gamma"))
      (should-not etaf-component-test-rows-rendered)
      ;; Changing one label re-renders that row alone.
      (setq etaf-component-test-rows-rendered nil)
      (etaf-set-value labels (list "alpha" "beta edited" "gamma"))
      (should (equal '("beta edited") etaf-component-test-rows-rendered))
      (should (equal '("alpha" "beta edited" "gamma") (etaf-test-lines)))
      (let ((report (etaf-runtime-update-report runtime)))
        (should (eq 'lines (plist-get report :strategy)))
        (should (= 1 (plist-get report :edits))))
      ;; Inserting a row keeps every unchanged row's instance.
      (setq etaf-component-test-rows-rendered nil)
      (etaf-set-value labels (list "delta" "alpha" "beta edited" "gamma"))
      (should (equal '("delta") etaf-component-test-rows-rendered))
      (should (equal '("delta" "alpha" "beta edited" "gamma")
                     (etaf-test-lines))))))

(ert-deftest etaf-component-error-boundary-handles-errors ()
  "The error boundary returns the handler's value for signaled errors."
  (should (equal (etaf-error-boundary-run (lambda () (error "boom"))
                                          (lambda (err) (cadr err)))
                 "boom"))
  (should (= (etaf-error-boundary-run (lambda () 4) #'ignore) 4)))

(ert-deftest etaf-component-unknown-component-signals ()
  "Unknown Component tags are rejected at View construction."
  (should-error (etaf-node 'etaf-component-test-does-not-exist nil nil)))

(defvar etaf-component-test--portal-captured nil
  "Records (RUNTIME CONTEXT-VALUE) observed inside a cross-Runtime projected slot.")

(etaf-define-component etaf-component-test--portal-probe ()
  "Record the Runtime and inherited Context inside a projected slot."
  :bindings ((rt (etaf-current-runtime))
             (ctx (etaf-inject 'portal-tag nil)))
  :setup
  (etaf-on-mounted
   (lambda ()
     (setq etaf-component-test--portal-captured (cons rt ctx))))
  :render
  (etaf-view (text (expr (format "probe:%s" ctx)))))

(etaf-define-component etaf-component-test--portal-sender (&key sink)
  "Capture default slot in parent Runtime and deliver it to SINK."
  :render
  (progn
    (funcall sink (etaf-current-slot 'default))
    (etaf-view (text "sender"))))

(etaf-define-component etaf-component-test--portal-provider (&key sink)
  "Provide a Context value around a cross-Runtime slot sender."
  :setup (etaf-provide 'portal-tag 'from-parent)
  :render
  (etaf-view
   (etaf-component-test--portal-sender :sink sink
     (etaf-component-test--portal-probe))))

(ert-deftest etaf-component-slot-cross-runtime-rebinds-target-runtime ()
  "A slot projected into another Runtime binds target Runtime while keeping Context."
  (let ((parent-buf (generate-new-buffer " *etaf-slot-parent*"))
        (child-buf (generate-new-buffer " *etaf-slot-child*"))
        (captured-slot nil)
        (etaf-component-test--portal-captured nil))
    (unwind-protect
        (progn
          (etaf-mount parent-buf
                      (etaf-view
                       (etaf-component-test--portal-provider
                        :sink (lambda (slot) (setq captured-slot slot)))))
          (should captured-slot)
          (etaf-mount child-buf
                      (lambda () (etaf-node 'column nil captured-slot)))
          (let ((child-rt (etaf-runtime-for-buffer child-buf)))
            (should (eq (car etaf-component-test--portal-captured) child-rt))
            (should (eq (cdr etaf-component-test--portal-captured) 'from-parent))
            (with-current-buffer child-buf
              (should (string-match-p "probe:from-parent" (buffer-string))))))
      (when-let* ((rt (etaf-runtime-for-buffer child-buf))) (etaf-unmount rt))
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf))) (etaf-unmount rt))
      (when (buffer-live-p child-buf) (kill-buffer child-buf))
      (when (buffer-live-p parent-buf) (kill-buffer parent-buf)))))

(etaf-define-component etaf-component-test--theme-grid (&key theme-ref state-ref)
  "Provide reactive THEME-REF over a grid of plain-prop Host nodes."
  :setup (etaf-theme-provide theme-ref)
  :render
  (let* ((st (etaf-value state-ref))
         (count (plist-get st :count))
         (use-token (plist-get st :use-token))
         (color (plist-get st :color)))
    (etaf-node
     'column nil
     (cl-loop for i from 0 below count
              collect (etaf-node
                       'box '(:width stretch)
                       (list (etaf-node
                              'text
                              (if use-token
                                  (list :color (etaf-theme-token :accent))
                                (list :color color))
                              (list (format "row-%03d" i)))))))))

(ert-deftest etaf-component-reactive-theme-plain-host-patch-and-large-prune ()
  "Plain-prop Hosts patched under a reactive theme stay theme-reactive and prune >100 observers cleanly."
  (let* ((theme-dark (list :accent "#58A6FF"))
         (theme-light (list :accent "#0969DA"))
         (theme-ref (etaf-ref theme-dark))
         (state-ref (etaf-ref (list :count 120 :use-token nil :color "#112233")))
         (buf (generate-new-buffer " *etaf-theme-patch*"))
         (ref-buf (generate-new-buffer " *etaf-theme-patch-fresh*")))
    (unwind-protect
        (progn
          (etaf-mount buf
                      (etaf-view (etaf-component-test--theme-grid
                                  :theme-ref theme-ref
                                  :state-ref state-ref)))
          ;; Patch plain literal color -> another literal color -> theme token
          ;; while reusing the theme-tracking effect.
          (etaf-set-value state-ref (list :count 120 :use-token nil :color "#445566"))
          (etaf-set-value state-ref (list :count 120 :use-token t :color "#445566"))
          ;; Switch reactive theme and verify patched Hosts receive the new token color.
          (etaf-set-value theme-ref theme-light)
          ;; Drop 80 of 120 rows to trigger large-observer pruning (>100 -> 40),
          ;; then switch theme back and check differential equivalence against a fresh mount.
          (etaf-set-value state-ref (list :count 40 :use-token t :color "#445566"))
          (etaf-set-value theme-ref theme-dark)
          (let ((fresh-theme (etaf-ref theme-dark))
                (fresh-state (etaf-ref (list :count 40 :use-token t :color "#445566"))))
            (etaf-mount ref-buf
                        (etaf-view (etaf-component-test--theme-grid
                                    :theme-ref fresh-theme
                                    :state-ref fresh-state))))
          (let ((rt-inc (etaf-runtime-for-buffer buf))
                (rt-ref (etaf-runtime-for-buffer ref-buf)))
            (should (equal (with-current-buffer buf (buffer-string))
                           (with-current-buffer ref-buf (buffer-string))))
            (let ((inc-colors (cl-loop for n in (plist-get (car (etaf-runtime-host-tree rt-inc)) :children)
                                       collect (plist-get (plist-get (car (plist-get n :children)) :props) :color)))
                  (ref-colors (cl-loop for n in (plist-get (car (etaf-runtime-host-tree rt-ref)) :children)
                                       collect (plist-get (plist-get (car (plist-get n :children)) :props) :color))))
              (should (= (length inc-colors) 40))
              (should (cl-every (lambda (c) (equal c "#58A6FF")) inc-colors))
              (should (equal inc-colors ref-colors)))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when-let* ((rt (etaf-runtime-for-buffer ref-buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p ref-buf) (kill-buffer ref-buf)))))

(ert-deftest etaf-component-indexed-keyed-patch-rollback-and-key-index-sync ()
  "Large (>=16) keyed/unkeyed reconciliation, tagged transaction rollback, and indexed key/region/number/cue sync stay exact."
  (let* ((items-ref (etaf-ref (cl-loop for i from 1 to 24 collect (list i (format "K%02d" i)))))
         (unkeyed-ref (etaf-ref '("U1" "U2" "U3")))
         (fail-ref (etaf-ref nil))
         (extras-ref (etaf-ref nil))
         (pressed nil)
         (buf (generate-new-buffer " *etaf-idx-patch*"))
         (ref-buf (generate-new-buffer " *etaf-idx-fresh*"))
         (make-view
          (lambda (items unkeyed fail extras)
            (etaf-view
             (column
              :ref 'root
              :keys (list (list "g" (lambda () (push 'g pressed)) "Go"))
              (expr
               (let ((xs (etaf-value items))
                     (us (etaf-value unkeyed))
                     (ex (etaf-value extras)))
                 (append
                  (when ex
                    (list
                     (etaf-node
                      'box
                      '(:ref reg-a :pane (:id main :label "Main" :enter num-1))
                      (list
                       (etaf-node 'box '(:ref num-1 :tab-index 0)
                                  (list (etaf-node 'text nil '("One"))))))))
                  (mapcar (lambda (entry)
                            (etaf-node 'box
                                       (list :key (car entry)
                                             :on-press (lambda () (push (car entry) pressed)))
                                       (list (etaf-node 'text nil (list (cadr entry))))))
                          xs)
                  (mapcar (lambda (s)
                            (etaf-node 'box nil (list (etaf-node 'text nil (list s)))))
                          us))))
              (expr
               (when (etaf-value fail)
                 (error "Simulated render failure after partial work"))))))))
    (unwind-protect
        (progn
          (etaf-mount buf (funcall make-view items-ref unkeyed-ref fail-ref extras-ref)
                      '(:viewport-width 80 :viewport-height 40))
          ;; 1. Reorder, partial overlap, duplicate unkeyed FIFO, then full 24-key replacement.
          (let ((seq-steps
                 (list (list (cl-loop for i from 10 to 33 collect (list i (format "S%02d" i)))
                             '("U1b" "U2b"))
                       (list (nreverse (cl-loop for i from 10 to 33 collect (list i (format "R%02d" i))))
                             '("U1c" "U2c" "U3c" "U4c"))
                       (list (cl-loop for i from 100 to 123 collect (list i (format "J%03d" i)))
                             '("Ufinal")))))
            (dolist (step seq-steps)
              (etaf-batch
                (etaf-set-value items-ref (nth 0 step))
                (etaf-set-value unkeyed-ref (nth 1 step)))
              ;; Compare incrementally patched buffer against a fresh mount.
              (let ((f-items (etaf-ref (nth 0 step)))
                    (f-unkeyed (etaf-ref (nth 1 step)))
                    (f-fail (etaf-ref nil))
                    (f-extras (etaf-ref nil)))
                (etaf-mount ref-buf (funcall make-view f-items f-unkeyed f-fail f-extras)
                            '(:viewport-width 80 :viewport-height 40))
                (should (equal (with-current-buffer buf (buffer-string))
                               (with-current-buffer ref-buf (buffer-string))))
                (etaf-unmount (etaf-runtime-for-buffer ref-buf)))))
          ;; 2. Verify root :keys still works after cell-only updates without recompiling on noise.
          (with-current-buffer buf
            (let ((cmd (key-binding (kbd "g"))))
              (should (commandp cmd))
              (call-interactively cmd)))
          (should (eq (car pressed) 'g))
          ;; 3. Dynamically add and remove :pane; verify live pane-hosts index sync.
          (let ((rt (etaf-runtime-for-buffer buf)))
            (should (null (etaf-runtime-sorted-host-refs
                           rt (etaf-runtime-ext-get rt 'pane-hosts))))
            (etaf-set-value extras-ref t)
            (let ((hosts (etaf-runtime-sorted-host-refs
                          rt (etaf-runtime-ext-get rt 'pane-hosts))))
              (should (= (length hosts) 1))
              (should (eq (plist-get (plist-get (etaf-runtime-host-props-for rt (car hosts)) :pane) :id)
                          'main)))
            (etaf-set-value extras-ref nil)
            (should (null (etaf-runtime-sorted-host-refs
                           rt (etaf-runtime-ext-get rt 'pane-hosts)))))
          ;; 4. Transactional rollback preserves exact prior buffer when a sibling update fails.
          (let ((before (with-current-buffer buf (buffer-string))))
            (should-error
             (etaf-batch
               (etaf-set-value items-ref (cl-loop for i from 200 to 219 collect (list i (format "BAD%d" i))))
               (etaf-set-value fail-ref t)))
            (should (equal (with-current-buffer buf (buffer-string)) before))))
      (when-let* ((rt (etaf-runtime-for-buffer buf))) (etaf-unmount rt))
      (when-let* ((rt (etaf-runtime-for-buffer ref-buf))) (etaf-unmount rt))
      (when (buffer-live-p buf) (kill-buffer buf))
      (when (buffer-live-p ref-buf) (kill-buffer ref-buf)))))

(defun etaf-component-loading-test-write (file name &optional suffix)
  "Write a public Component NAME into FILE with optional SUFFIX."
  (with-temp-file file
    (insert ";;; -*- lexical-binding: t; -*-\n(require 'etaf)\n")
    (prin1 `(etaf-define-component ,name (&key label on-setup)
              :bindings ((count (etaf-ref 0)))
              :setup (funcall on-setup count)
              :view (text (expr (format "%s %d%s" label (etaf-value count) ,(or suffix "")))))
           (current-buffer))
    (insert "\n")))

(ert-deftest etaf-component-library-reload-retains-live-state ()
  "Source and bytecode reloads keep the definition and its mounted state."
  (let* ((directory (make-temp-file "etaf-component-load-" t))
         (file (expand-file-name "component.el" directory))
         (name (intern (make-temp-name "etaf-loading-")))
         (setups 0)
         state)
    (unwind-protect
        (progn
          (etaf-component-loading-test-write file name)
          (load file nil t t)
          (let* ((ready (lambda (value) (setq state value) (cl-incf setups)))
                 (view (etaf-ref (etaf-node name (list :label "first" :on-setup ready) nil))))
            (etaf-test-with-mount (runtime (etaf-view (fragment (expr (etaf-value view)))))
              (ignore runtime)
              (setf (etaf-value state) 7)
              (let ((byte-compile-error-on-warn t))
                (should (byte-compile-file file)))
              (load (byte-compile-dest-file file) nil t t)
              (load file nil t t)
              (setf (etaf-value view)
                    (etaf-node name (list :label "after" :on-setup ready) nil))
              (etaf-runtime-flush)
              (should (= setups 1))
              (should (string-match-p "after 7" (buffer-substring-no-properties (point-min) (point-max)))))))
      (delete-directory directory t))))

(ert-deftest etaf-component-library-conflicts-preserve-the-definition ()
  "Other libraries and changed declarations fail; deliberate replacement works."
  (let* ((directory (make-temp-file "etaf-component-conflict-" t))
         (file (expand-file-name "component.el" directory))
         (other (expand-file-name "other.el" directory))
         (name (intern (make-temp-name "etaf-loading-"))))
    (unwind-protect
        (progn
          (etaf-component-loading-test-write file name)
          (load file nil t t)
          (copy-file file other)
          (should-error (load other nil t t) :type 'etaf-component-call-error)
          (etaf-component-loading-test-write file name " changed")
          (should-error (load file nil t t) :type 'etaf-component-call-error)
          (etaf-test-with-mount (runtime (etaf-node name (list :label "old" :on-setup #'ignore) nil))
            (ignore runtime)
            (should (string-match-p "old 0" (buffer-substring-no-properties (point-min) (point-max))))
            (should-not (string-match-p "changed" (buffer-substring-no-properties (point-min) (point-max)))))
          (etaf-component-redefine-run (lambda () (load file nil t t)))
          (etaf-test-with-mount (runtime (etaf-node name (list :label "new" :on-setup #'ignore) nil))
            (ignore runtime)
            (should (string-match-p "new 0 changed" (buffer-substring-no-properties (point-min) (point-max))))))
      (delete-directory directory t))))

(ert-deftest etaf-component-evaluated-duplicates-retain-lexical-captures ()
  "Identical evaluated declarations are not library reloads or new captures."
  (let* ((name (intern (make-temp-name "etaf-evaluated-")))
         (definition `(etaf-define-component ,name () :view (text (expr captured))))
         (define (lambda (value)
                   (eval `(let ((captured ,value)) ,definition) t))))
    (funcall define "first")
    (should-error (funcall define "second") :type 'etaf-component-call-error)
    (etaf-test-with-mount (runtime (etaf-node name nil nil))
      (ignore runtime)
      (should (string-match-p "first" (buffer-substring-no-properties (point-min) (point-max)))))
    (etaf-component-redefine-run (lambda () (funcall define "replacement")))
    (etaf-test-with-mount (runtime (etaf-node name nil nil))
      (ignore runtime)
      (should (string-match-p "replacement" (buffer-substring-no-properties (point-min) (point-max)))))))

(etaf-define-component etaf-component-test-lazy-render
    (&key flag active-val inactive-val on-render)
  :render
  (progn
    (when on-render (funcall on-render))
    (let ((chosen (if flag (concat "A:" active-val) (concat "B:" inactive-val))))
      (etaf-view (text chosen)))))

(ert-deftest etaf-component-render-tracks-only-evaluated-props ()
  "A `:render' component subscribes lazily only to props actually read."
  (let* ((flag (etaf-ref t))
         (a (etaf-ref "A1"))
         (b (etaf-ref "B1"))
         (renders 0)
         (count-fn (lambda () (cl-incf renders))))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (etaf-component-test-lazy-render
           :flag (expr (etaf-value flag))
           :active-val (expr (etaf-value a))
           :inactive-val (expr (etaf-value b))
           :on-render count-fn)))
      (ignore runtime)
      (should (= renders 1))
      (should (string-match-p "A:A1" (buffer-substring-no-properties (point-min) (point-max))))
      ;; Mutating unread `b' must NOT re-render the `:render' component.
      (setf (etaf-value b) "B2")
      (etaf-runtime-flush)
      (should (= renders 1))
      ;; Mutating read `a' DOES re-render.
      (setf (etaf-value a) "A2")
      (etaf-runtime-flush)
      (should (= renders 2))
      (should (string-match-p "A:A2" (buffer-substring-no-properties (point-min) (point-max))))
      ;; Flipping `flag' switches dependency to `b'.
      (setf (etaf-value flag) nil)
      (etaf-runtime-flush)
      (should (= renders 3))
      (should (string-match-p "B:B2" (buffer-substring-no-properties (point-min) (point-max))))
      ;; Now `a' is unread and mutating it must NOT re-render.
      (setf (etaf-value a) "A3")
      (etaf-runtime-flush)
      (should (= renders 3)))))

(etaf-define-component etaf-component-test-compiler-shadow-render
    (&key index count arm form props)
  :render
  (let ((label (format "%s:%s:%s:%s" count arm form props)))
    (etaf-view
     (row
       (box :if (= index 0) (text (expr (concat "first:" label))))
       (box :else t (text (expr (concat "rest:" label))))))))

(ert-deftest etaf-component-render-props-do-not-shadow-view-compiler-locals ()
  "Prop names matching blueprint compiler locals expand and render cleanly."
  (let ((idx (etaf-ref 0)))
    (etaf-test-with-mount
        (runtime
         (etaf-view
          (etaf-component-test-compiler-shadow-render
           :index (expr (etaf-value idx))
           :count 3 :arm "a" :form "f" :props "p")))
      (ignore runtime)
      (should (string-match-p
               "first:3:a:f:p"
               (buffer-substring-no-properties (point-min) (point-max))))
      (setf (etaf-value idx) 1)
      (etaf-runtime-flush)
      (should (string-match-p
               "rest:3:a:f:p"
               (buffer-substring-no-properties (point-min) (point-max)))))))

(provide 'etaf-component-tests)

;;; etaf-component-tests.el ends here
