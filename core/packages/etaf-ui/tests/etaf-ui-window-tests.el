;;; etaf-ui-window-tests.el --- Controlled panel and window contracts -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'etaf-ui)
(require 'ebox)

(ert-deftest etaf-ui-window-reactive-geometry-preserves-content-and-input ()
  "Move, resize and layer changes preserve the controlled content and input."
  (let ((buffer (generate-new-buffer " *etaf-ui-window-reactive*"))
        (x (etaf-ref '(px 4))) (y (etaf-ref '(lh 1)))
        (width (etaf-ref '(px 260))) (height (etaf-ref '(lh 12)))
        (z (etaf-ref 1)) (checked (etaf-ref nil)))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (etaf-ui-window :title "Inspector" :ref 'window :x x :y y
                         :width width :height height :z-index z
                         (etaf-ui-checkbox :ref 'toggle :label "Preserved" :bind checked))))
          (let* ((runtime (etaf-runtime-for-buffer buffer))
                 (original (etaf-runtime-host-props-for runtime 'window)))
            (etaf-dispatch-event runtime 'toggle 'press)
            (should (etaf-value checked))
            (dolist (rectangle '((44 3 320 14 2) (12 2 240 10 3)))
              (progn
                (etaf-set-value x (list 'px (nth 0 rectangle)))
                (etaf-set-value y (list 'lh (nth 1 rectangle)))
                (etaf-set-value width (list 'px (nth 2 rectangle)))
                (etaf-set-value height (list 'lh (nth 3 rectangle)))
                (etaf-set-value z (nth 4 rectangle)))
              (etaf-runtime-flush runtime)
              (let ((props (etaf-runtime-host-props-for runtime 'window)))
                (should (equal (plist-get props :left) (etaf-value x)))
                (should (equal (plist-get props :top) (etaf-value y)))
                (should (equal (plist-get props :width) (etaf-value width)))
                (should (equal (plist-get props :height) (etaf-value height)))
                (should (= (plist-get props :z-index) (etaf-value z))))
              (should (etaf-host-ref-position runtime 'toggle))
              (should (etaf-value checked))
              (with-current-buffer buffer
                (should (string-match-p "Preserved" (buffer-string)))))
            (should (equal (plist-get original :left) '(px 4)))
            (etaf-dispatch-event runtime 'toggle 'press)
            (should-not (etaf-value checked))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (kill-buffer buffer))))

(ert-deftest etaf-ui-window-keeps-geometry-and-mode-controlled ()
  "Window geometry is projected from caller refs and mode only changes content."
  (let ((buffer-name " *etaf-ui-window-controlled-test*")
        (x (etaf-ref '(px 4)))
        (y (etaf-ref '(lh 1)))
        (mode (etaf-ref 'normal)))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-window :title "Inspector" :ref 'window
                         :chrome-ref 'window-chrome
                         :x x :y y :width '(px 260) :height '(lh 12)
                         :mode mode
                         (etaf-ui-label :text "Body"))))
          (let* ((runtime (etaf-runtime-for-buffer buffer-name))
                 (properties (etaf-runtime-host-props-for runtime 'window)))
            (should (equal (plist-get properties :position) 'absolute))
            (should (equal (plist-get properties :left) (etaf-value x)))
            (should (equal (plist-get properties :top) (etaf-value y)))
            (should (string-match-p "Body"
                                    (with-current-buffer buffer-name
                                      (buffer-string))))
            (setf (etaf-value mode) 'maximized)
            (should (string-match-p
                     "etaf-window maximized"
                     (plist-get (etaf-runtime-host-props-for runtime 'window) :class)))
            (should (string-match-p
                     "etaf-window-chrome maximized"
                     (plist-get (etaf-runtime-host-props-for runtime 'window-chrome)
                                :class)))
            (setf (etaf-value mode) 'minimized)
            (should-not (string-match-p "Body"
                                        (with-current-buffer buffer-name
                                          (buffer-string))))
            (should (equal (plist-get (etaf-runtime-host-props-for runtime 'window)
                                      :left)
                           (etaf-value x)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-window-forwards-chrome-and-resize-gestures ()
  "Title and handle gestures reach caller callbacks with their public payloads."
  (let ((buffer-name " *etaf-ui-window-gesture-test*")
        moves resizes actions)
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-window :title "Inspector" :ref 'window
                         :chrome-ref 'window-chrome
                         :resize-refs '((right . window-resize-right))
                         :width '(px 260) :height '(lh 12)
                         :on-move (lambda (gesture) (push gesture moves))
                         :on-resize (lambda (edge gesture)
                                      (push (list edge gesture) resizes))
                         :on-close (lambda () (push 'close actions))
                         (etaf-ui-label :text "Body"))))
          (let ((runtime (etaf-runtime-for-buffer buffer-name)))
            (etaf-dispatch-event runtime 'window-chrome 'drag
                                 '(:phase move :delta (3 . 4)) t)
            (etaf-dispatch-event runtime 'window-resize-right 'drag
                                 '(:phase end :delta (8 . 0)) t)
            (etaf-dispatch-event runtime
                                 ;; Close is the final generated Button in the
                                 ;; chrome and is intentionally tested through
                                 ;; its semantic label lookup below.
                                 (car (cl-find-if
                                       (lambda (entry)
                                         (equal "Close"
                                                (plist-get (cdr entry) :aria-label)))
                                       (etaf-runtime-host-props-entries runtime)))
                                 'press)
            (should (= (length moves) 1))
            (should (equal (caar resizes) 'right))
            (should (equal (plist-get (cadar resizes) :phase) 'end))
            (should (equal actions '(close)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-window-moves-and-resizes-from-keys-inside-it ()
  "Focus entering a window activates it; M-arrows move it, M-S-arrows resize it."
  (let ((buffer-name " *etaf-ui-window-keys-test*")
        moves resizes (focused 0))
    (unwind-protect
        (progn
          (etaf-mount
           buffer-name
           (etaf-view
            (etaf-ui-window :title "Inspector" :width '(px 260) :height '(lh 12)
                         :on-move (lambda (gesture) (push gesture moves))
                         :on-resize (lambda (edge gesture)
                                      (push (cons edge gesture) resizes))
                         :on-focus (lambda () (cl-incf focused))
                         (etaf-ui-button :label "Body" :ref 'body
                                      :on-press #'ignore))))
          (with-current-buffer buffer-name
            (etaf-focus (etaf-runtime-for-buffer buffer-name) 'body)
            (should (= focused 1))
            (dolist (key '("M-<right>" "M-S-<down>" "M-S-<left>"))
              (call-interactively (key-binding (kbd key) t)))
            (let ((move-end (cl-find 'end moves
                                     :key (lambda (g) (plist-get g :phase)))))
              (should (> (car (plist-get move-end :delta)) 0))
              (should (plist-get move-end :keyboard)))
            (let ((ends (cl-remove-if-not
                         (lambda (entry) (eq (plist-get (cdr entry) :phase) 'end))
                         (reverse resizes))))
              (should (equal (mapcar #'car ends) '(bottom right)))
              (should (> (cdr (plist-get (cdar ends) :delta)) 0))
              (should (< (car (plist-get (cdadr ends) :delta)) 0)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer-name)))
        (etaf-unmount runtime))
      (when-let* ((buffer (get-buffer buffer-name)))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-resizable-panel-rejects-unknown-edge ()
  "Resize edge input is checked before a Component is mounted."
  (should-error
   (etaf-mount " *etaf-ui-window-invalid-test*"
               (etaf-view
                (etaf-ui-resizable-panel :resize-edges '(diagonal))))
   :type 'etaf-component-call-error)
  (when-let* ((buffer (get-buffer " *etaf-ui-window-invalid-test*")))
    (kill-buffer buffer)))

(etaf-define-component etaf-ui-window-test-viewport (&key seen)
  "Record the Component subtree's viewport into the cons cell SEEN."  :setup
  (progn
    (etaf-watch-effect
     (lambda () (setcar seen (etaf-viewport))))
    nil)
  :view (text "body"))

(ert-deftest etaf-ui-window-body-reads-the-content-region ()
  "Window body content reads the window's content box as its viewport."
  (let ((buffer (generate-new-buffer " *etaf-ui-window-viewport*"))
        (height (etaf-ref '(lh 12)))
        (seen (cons nil nil)))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (etaf-ui-window :title "Viewport" :width '(px 260) :height height
                         (etaf-ui-window-test-viewport :seen seen))))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (should (consp (car seen)))
            (should (< 0 (car (car seen)) 260))
            (should (= (cdr (car seen)) 11))
            (etaf-set-value height '(lh 20))
            (etaf-runtime-flush runtime)
            (should (= (cdr (car seen)) 19))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (kill-buffer buffer))))

(ert-deftest etaf-ui-window-full-bleed-body-reaches-the-frame-edges ()
  "A full-bleed window gives its body the edge cells of its handles."
  (dolist (sample '((t 11) (nil 10)))
    (let ((buffer (generate-new-buffer " *etaf-ui-window-bleed*"))
          (seen (cons nil nil)))
      (unwind-protect
          (progn
            (etaf-mount
             buffer
             (etaf-view
              (etaf-ui-window :title "Bleed" :width '(px 260) :height '(lh 12)
                           :full-bleed (car sample)
                           :resize-refs '((bottom-right . bleed-bottom-right))
                           :on-resize (lambda (_edge _gesture) nil)
                           (etaf-ui-window-test-viewport :seen seen))))
            (should (= (cdr (car seen)) (cadr sample))))
        (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
          (etaf-unmount runtime))
        (kill-buffer buffer)))))

(ert-deftest etaf-ui-window-full-bleed-handles-own-edge-input ()
  "All eight full-bleed handles remain painted targets after geometry changes."
  (let ((buffer (generate-new-buffer " *etaf-ui-window-edge-input*"))
        (width (etaf-ref '(px 360))) (height (etaf-ref '(lh 12)))
        (edges '(left right top bottom top-left top-right bottom-left bottom-right)))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (etaf-ui-window :title "Edges" :width width :height height :full-bleed t
                         :on-focus #'ignore :on-resize (lambda (_edge _gesture) nil)
                         :resize-refs (mapcar (lambda (edge) (cons edge edge)) edges)
                         (box :padding '((lh 0) (px 8))
                              (etaf-ui-button :ref 'body-action :label "Action" :pointer 'hand
                                           :on-press #'ignore)))))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (dolist (size '((360 12) (420 16) (260 8)))
              (etaf-set-value width (list 'px (car size)))
              (etaf-set-value height (list 'lh (cadr size)))
              (etaf-runtime-flush runtime)
              (with-current-buffer buffer
                (dolist (edge edges)
                  (let ((position (etaf-host-ref-position runtime edge)))
                    (should position)
                    (should (eq edge (etaf-host-ref-at runtime position)))
                    (should (eq (get-text-property position 'pointer)
                                (cond ((memq edge '(left right)) 'hdrag)
                                      ((memq edge '(top bottom)) 'vdrag)
                                      (t 'nhdrag))))))
                (should (eq 'hand (get-text-property
                                  (etaf-host-ref-position runtime 'body-action) 'pointer)))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (kill-buffer buffer))))

(ert-deftest etaf-ui-window-full-bleed-handles-leave-the-body-painted ()
  "A full-bleed handle is a hit surface: the body's own paint stays visible."
  (let* ((buffer (generate-new-buffer " *etaf-ui-window-bleed-paint*"))
         (width (etaf-ref '(px 360))) (height (etaf-ref '(lh 12)))
         (edges '(left right bottom))
         (background
          (lambda (position)
            (let ((face (get-text-property position 'face)))
              (cond ((and (listp face) (plist-get face :background))
                     (plist-get face :background))
                    ((listp face)
                     (cl-some (lambda (attributes)
                                (and (listp attributes)
                                     (plist-get attributes :background)))
                              face))
                    ((and (symbolp face) face)
                     (face-attribute face :background nil t)))))))
    (unwind-protect
        (progn
          (etaf-mount
           buffer
           (etaf-view
            (etaf-ui-window :title "Paint" :width width :height height
                         :full-bleed t
                         :on-resize (lambda (_edge _gesture) nil)
                         :resize-refs (mapcar (lambda (edge) (cons edge edge)) edges)
                         (box :width 'stretch :height 'stretch
                              :background-color "#ff0000"
                              (text "X")))))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (with-current-buffer buffer
              (dolist (edge edges)
                (let ((position (etaf-host-ref-position runtime edge)))
                  (should position)
                  ;; The handle still owns the pointer...
                  (should (get-text-property position 'pointer))
                  ;; ...while the body's paint shows through it.
                  (should (equal (color-values (funcall background position))
                                 (color-values "#ff0000"))))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (kill-buffer buffer))))

(ert-deftest etaf-ui-pane-resizer-reports-clamped-widths ()
  "Dragging a pane resizer reports clamped widths and the final one on release."
  (let ((buffer (generate-new-buffer " *resizer test*"))
        (size (etaf-ref 200)) ends)
    (unwind-protect
        (progn
          (etaf-mount buffer
                      (lambda ()
                        (etaf-view
                         (row :height '(lh 1)
                              (box :width (list 'px (etaf-value size)) "pane")
                              (etaf-ui-pane-resizer
                               :ref 'pane-resizer
                               :size size :min 120 :max 300
                               :on-change (lambda (w) (etaf-set-value size w))
                               :on-end (lambda (w) (push w ends))))))
                      '(:viewport-width 600 :viewport-height 4))
          (let* ((runtime (etaf-runtime-for-buffer buffer))
                 (ref 'pane-resizer)
                 (drag (lambda (phase dx)
                         (etaf-dispatch-event
                          runtime ref 'drag
                          (list :phase phase :delta (cons dx 0) :buffer buffer)
                          t))))
            (should ref)
            (funcall drag 'start 0)
            (funcall drag 'move 40)
            (should (= (etaf-value size) 240))
            (funcall drag 'move 500)
            (should (= (etaf-value size) 300))
            (funcall drag 'end -500)
            (should (= (etaf-value size) 120))
            (should (equal ends '(120)))
            (with-current-buffer buffer
              (etaf-focus runtime ref)
              (call-interactively (key-binding (kbd "<right>") t))
              (etaf-runtime-flush runtime)
              (should (> (etaf-value size) 120))
              (should (= (length ends) 2))
              (should-not (eq (key-binding (kbd "<up>") t)
                              (key-binding (kbd "<right>") t))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
        (etaf-unmount runtime))
      (when (buffer-live-p buffer)
        (kill-buffer buffer)))))

(defun etaf-ui-resize-test--view (width height activate)
  "Return a catalog window with controlled WIDTH, HEIGHT and ACTIVATE."
  (etaf-view
   (box :width '(px 720) :height '(lh 30) :position 'relative
        :background-color "#EAF0F6"
     (etaf-ui-window :id "window" :ref 'window :title "Inspector"
                  :chrome-ref 'title :x '(px 16) :y '(lh 2)
                  :width width :height height
                  :resize-refs '((left . left) (right . right)
                                 (top . top) (bottom . bottom)
                                 (top-left . top-left) (top-right . top-right)
                                 (bottom-left . bottom-left) (bottom-right . bottom-right))
                  :on-resize (lambda (_edge _gesture) nil)
                  :on-close activate
       (box :width '(px 480) :height '(lh 6) :wrap-mode 'none :overflow 'hidden
         (text "Fixed content: 0123456789 abcdefghijklmnopqrstuvwxyz\nSecond line."))))))

(defun etaf-ui-resize-test--fresh (buffer view)
  "Compare BUFFER's painted text and native properties with a fresh mount of VIEW."
  (let ((fresh (generate-new-buffer " *catalog resize fresh*")))
    (unwind-protect
        (let ((actual (with-current-buffer buffer (buffer-string)))
              (expected (progn (etaf-mount fresh view)
                               (with-current-buffer fresh (buffer-string)))))
          (should (equal (substring-no-properties actual) (substring-no-properties expected)))
          (dotimes (index (length actual))
            (dolist (property '(display face font-lock-face pointer help-echo mouse-face))
              (should (equal (get-text-property index property actual)
                             (get-text-property index property expected))))))
      (when-let* ((runtime (etaf-runtime-for-buffer fresh))) (etaf-unmount runtime))
      (kill-buffer fresh))))

(ert-deftest etaf-ui-window-resize-keeps-chrome-and-input ()
  "A real window resizes with current title, corners, geometry and action targets."
  (let ((buffer (generate-new-buffer " *catalog retained resize*"))
        (width (etaf-ref '(px 320) :test #'equal))
        (height (etaf-ref '(lh 12) :test #'equal)) (clicks 0))
    (unwind-protect
        (progn
          (etaf-mount buffer (etaf-ui-resize-test--view width height
                              (lambda () (setq clicks (1+ clicks)))))
          (let* ((runtime (etaf-runtime-for-buffer buffer))
                 (close (car (cl-find-if
                              (lambda (entry) (equal (plist-get (cdr entry) :aria-label) "Close"))
                              (etaf-runtime-host-props-entries runtime)))))
            (dolist (size '((352 14) (280 10) (440 16) (320 12)))
              (let ((revision (etaf-runtime-revision runtime)))
                (etaf-batch
                  (etaf-set-value width (list 'px (car size)))
                  (etaf-set-value height (list 'lh (cadr size))))
                (should (= (1+ revision) (etaf-runtime-flush runtime))))
              (should (equal (plist-get (etaf-runtime-host-props-for runtime 'window) :width)
                             (etaf-value width)))
              (dolist (reference '(title left right top bottom top-left top-right bottom-left bottom-right))
                (should (etaf-host-ref-position runtime reference)))
              (etaf-ui-resize-test--fresh
               buffer (etaf-ui-resize-test--view width height #'ignore))
              (etaf-dispatch-event runtime close 'press))
            (should (= clicks 4))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest etaf-ui-window-resize-example-uses-controlled-handles ()
  "The real catalog example accepts native gesture phases and restores on quit."
  (let ((buffer (generate-new-buffer " *catalog resize example*")))
    (unwind-protect
        (progn
          (should (eq buffer (etaf-ui-window-resize-open buffer)))
          (let ((runtime (etaf-runtime-for-buffer buffer)))
            (etaf-dispatch-event runtime 'resize-bottom-right 'drag '(:phase start :delta (0 . 0)) t)
            (etaf-dispatch-event runtime 'resize-bottom-right 'drag '(:phase move :delta (20 . 2)) t)
            (should (equal (plist-get (etaf-runtime-host-props-for runtime 'resize-window) :width) '(px 380)))
            (etaf-dispatch-event runtime 'resize-bottom-right 'drag '(:phase cancel :reason quit :delta (20 . 2)) t)
            (should (equal (plist-get (etaf-runtime-host-props-for runtime 'resize-window) :width) '(px 360)))
            (should (equal (plist-get (etaf-runtime-host-props-for runtime 'resize-window) :height) '(lh 12)))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(defconst etaf-ui-resize-lock-test--edges
  '(left right top bottom top-left top-right bottom-left bottom-right))

(defun etaf-ui-resize-lock-test--run (component modifier ending)
  "Exercise COMPONENT's handles with MODIFIER and ENDING.
MODIFIER is a supported symbol, nil, or :default to omit the property.
ENDING is confirm, cancel or release.  Confirm must use the second press,
not later motion or release coordinates.  Cancel preserves subsequent input."
  (let ((last-input-event nil) (last-command-event nil)
        (buffer (generate-new-buffer " *etaf-ui-resize-lock*"))
        (refs (mapcar (lambda (edge) (cons edge (intern (format "resize-%s" edge))))
                      etaf-ui-resize-lock-test--edges))
        delivered)
    (unwind-protect
        (save-window-excursion
          (set-window-buffer (selected-window) buffer)
          (etaf-mount
           buffer
           (etaf-node
            'box '(:position relative :width (px 400) :height (lh 20))
            (list
             (etaf-node
              component
              (append
               (list :width '(px 260) :height '(lh 12) :resize-refs refs
                     :on-resize (lambda (edge gesture)
                                  (push (list edge (plist-get gesture :phase)
                                              (plist-get gesture :delta)) delivered)))
               (unless (eq modifier :default) (list :drag-lock-modifier modifier))
               (when (eq component 'etaf-ui-window) (list :title "Lock test")))
              (list "Body")))))
          (with-current-buffer buffer
            (let ((runtime (etaf-runtime-for-buffer buffer))
                  (window (selected-window)))
              (dolist (entry refs)
                (setq delivered nil)
                (let* ((position (etaf-host-ref-position runtime (cdr entry)))
                       (press-kind (if (eq modifier :default) 'S-down-mouse-1 's-down-mouse-1))
                       (release-kind (if (eq modifier :default) 'S-mouse-1 's-mouse-1))
                       (start (list window position '(2 . 2) 0))
                       (release (list window position '(3 . 2) 1))
                       (motion (list window position '(4 . 3) 2))
                       (finish (list window position '(5 . 4) 3))
                       (late (list window position '(6 . 5) 4))
                       (press (list press-kind start))
                       (command (key-binding (vector press) nil nil position))
                       (unread-command-events
                        (append
                         (list (list release-kind release))
                         (pcase ending
                           ('confirm (list (list 'mouse-movement motion)
                                           (list 'down-mouse-1 finish)
                                           (list 'mouse-movement late)
                                           (list 'mouse-1 late)))
                           ('cancel (list (list 'mouse-movement motion) 27)))
                         (list ?x))))
                  (should position)
                  (should (commandp command))
                  (funcall command press)
                  (should (equal unread-command-events '(?x)))
                  (should (cl-every (lambda (item) (eq (car item) (car entry))) delivered))
                  (let ((phases (mapcar #'cadr (reverse delivered))))
                    (should (equal phases
                                   (pcase ending
                                     ('confirm '(start move move end))
                                     ('cancel '(start move move cancel))
                                     ('release '(start end))))))
                  (when (eq ending 'confirm)
                    (should (equal (caddar delivered) '(3 . 2))))
                  (when (eq ending 'release)
                    (should (equal (caddar delivered) '(1 . 0))))
                  (should (etaf-host-ref-position runtime (cdr entry)))
                  (should-not (ebox-selector-query-buffer buffer ":active")))))))
      (when-let* ((runtime (etaf-runtime-for-buffer buffer))) (etaf-unmount runtime))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest etaf-ui-resize-lock-confirms-every-edge-and-corner ()
  "Window and standalone panel handles share Ebox's terminal-position contract."
  (etaf-ui-resize-lock-test--run 'etaf-ui-window :default 'confirm)
  (etaf-ui-resize-lock-test--run 'etaf-ui-window 'super 'confirm)
  (etaf-ui-resize-lock-test--run 'etaf-ui-resizable-panel 'super 'confirm))

(ert-deftest etaf-ui-resize-lock-cancels-and-releases-active-targets ()
  "Escape cancels locked resize once without swallowing the next command."
  (etaf-ui-resize-lock-test--run 'etaf-ui-window 'super 'cancel)
  (etaf-ui-resize-lock-test--run 'etaf-ui-resizable-panel 'super 'cancel))

(ert-deftest etaf-ui-resize-lock-nil-keeps-ordinary-release ()
  "Explicit nil and a standalone panel's default end at the first release."
  (etaf-ui-resize-lock-test--run 'etaf-ui-window nil 'release)
  (etaf-ui-resize-lock-test--run 'etaf-ui-resizable-panel nil 'release)
  (etaf-ui-resize-lock-test--run 'etaf-ui-resizable-panel :default 'release))

(ert-deftest etaf-ui-resize-lock-rejects-invalid-modifier ()
  "Unsupported modifiers fail at the public Component boundary."
  (dolist (component '(etaf-ui-window etaf-ui-resizable-panel))
    (should-error
     (etaf-render (etaf-node component '(:drag-lock-modifier invalid) nil))
     :type 'etaf-component-call-error)))

(provide 'etaf-ui-window-tests)
;;; etaf-ui-window-tests.el ends here
