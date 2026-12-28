;;; etaf-media-viewer-tests.el --- Public behavior tests for viewer & media card -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Exercise `etaf-media-viewer', `etaf-media-open' and `etaf-media-card'
;; through their rendered controls, Portal host integration and native keys.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'etaf)
(require 'etaf-media)

(defun etaf-media-viewer-test--control (runtime label)
  "Find the visible control with LABEL in RUNTIME's public Host properties."
  (car (cl-find-if
        (lambda (entry)
          (and (equal label (plist-get (cdr entry) :aria-label))
               (etaf-host-ref-position runtime (car entry))))
        (etaf-runtime-host-props-entries runtime))))

(defun etaf-media-viewer-test--key (key)
  "Execute the native command bound to KEY in the current test buffer."
  (let ((command (key-binding (kbd key))))
    (should (commandp command))
    (call-interactively command)))

(defun etaf-media-viewer-test--face-attr (face key)
  "Return the winning attribute KEY from Emacs FACE property value."
  (cond
   ((null face) nil)
   ((and (consp face) (keywordp (car face))) (plist-get face key))
   ((listp face)
    (cl-some (lambda (item) (etaf-media-viewer-test--face-attr item key)) face))
   (t nil)))

(ert-deftest etaf-media-viewer-owns-keys-browses-and-closes ()
  "An open viewer outranks application keys, browses, closes and returns focus."
  (with-temp-buffer
    (let* ((open (etaf-ref nil)) (index (etaf-ref 0)) (app-keys 0)
           (app-map (make-sparse-keymap)))
      (keymap-set app-map "x" (lambda () (interactive) (cl-incf app-keys)))
      (keymap-set app-map "n" (lambda () (interactive) (cl-incf app-keys)))
      (setq-local emulation-mode-map-alists
                  (cons (list (cons 'etaf-media-viewer-test-app app-map))
                        emulation-mode-map-alists))
      (setq-local etaf-media-viewer-test-app t)
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (box :ref 'thumb :role 'button :tab-index 0
                     :aria-label "Photo"
                     :on-press (lambda () (setf (etaf-value open) t))
                  (text "Photo"))
                (etaf-media-viewer
                 :open open :src "missing.png" :source-size '(400 . 300)
                 :title (format "Photo %d" (etaf-value index))
                 :caption "Harbor at dusk"
                 :on-close (lambda () (setf (etaf-value open) nil))
                 :on-previous (lambda () (etaf-update-value index #'1-))
                 :on-next (lambda () (etaf-update-value index #'1+))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer))))
              (etaf-focus runtime 'thumb)
              (etaf-activate runtime)
              (should (string-match-p "Photo 0" (buffer-string)))
              (should (string-match-p "Harbor at dusk" (buffer-string)))
              (should-not (etaf-host-ref-position runtime 'thumb))
              (etaf-media-viewer-test--key "n")
              (etaf-media-viewer-test--key "<right>")
              (should (= (etaf-value index) 2))
              (should (string-match-p "Photo 2" (buffer-string)))
              (etaf-media-viewer-test--key "<left>")
              (etaf-media-viewer-test--key "p")
              (should (= (etaf-value index) 0))
              (etaf-media-viewer-test--key "x")
              (should (= app-keys 0))
              (etaf-media-viewer-test--key "q")
              (should-not (etaf-value open))
              (should (eq 'thumb (etaf-focused-host-ref runtime)))
              (etaf-media-viewer-test--key "x")
              (should (= app-keys 1))
              (setf (etaf-value open) t)
              (etaf-media-viewer-test--key "<escape>")
              (should-not (etaf-value open))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-media-viewer-closes-on-backdrop-and-close-control ()
  "Clicking the preview, canvas, or outside never closes; Close button and Escape do."
  (with-temp-buffer
    (let ((open (etaf-ref t)) (closed 0) (outer-presses 0))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :ref 'root :width '(ch 80) :height '(lh 24)
                (box :ref 'bg-btn :role 'button :tab-index 0
                     :aria-label "Outer"
                     :on-press (lambda () (cl-incf outer-presses))
                  (text "Outer"))
                (etaf-media-viewer
                 :open open :src "missing.png" :source-size '(400 . 300)
                 :title "Album"
                 :on-close (lambda ()
                             (cl-incf closed)
                             (setf (etaf-value open) nil))))))
            (let ((runtime (etaf-runtime-for-buffer (current-buffer)))
                  (click (list 'mouse-1 (list (selected-window) 1 '(0 . 0) 0))))
              ;; Keyboard press on panel does not close.
              (let ((last-input-event ?\s))
                (etaf-dispatch-event runtime (etaf-media-viewer-test--control runtime "Album")
                                     'press))
              (should (= closed 0))
              ;; Pointer click on preview/panel canvas does NOT close.
              (let ((last-input-event click))
                (etaf-dispatch-event runtime (etaf-media-viewer-test--control runtime "Album")
                                     'press))
              (should (= closed 0))
              (should (etaf-value open))
              ;; Outside press on background control does NOT close the viewer.
              (let ((last-input-event click))
                (etaf-dispatch-event runtime 'bg-btn 'press))
              (should (= outer-presses 1))
              (should (= closed 0))
              (should (etaf-value open))
              ;; Top-right close button DOES close.
              (etaf-dispatch-event runtime (etaf-media-viewer-test--control runtime "Close (Esc)")
                                   'press)
              (should (= closed 1))
              (should-not (string-match-p "Album" (buffer-string)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-media-viewer-hides-the-mounted-buffer-cursor ()
  "Opening from another buffer hides and later restores the app buffer's cursor."
  (let ((app (generate-new-buffer " *viewer-app*"))
        (open (etaf-ref nil)))
    (unwind-protect
        (progn
          (with-current-buffer app
            (setq-local cursor-type 'bar)
            (etaf-mount
             app
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :src "missing.png" :source-size '(400 . 300)
                 :on-close (lambda () (setf (etaf-value open) nil)))))))
          (with-temp-buffer
            (setf (etaf-value open) t)
            (should (eq (buffer-local-value 'cursor-type (current-buffer))
                        (default-value 'cursor-type)))
            (should-not (buffer-local-value 'cursor-type app))
            (setf (etaf-value open) nil)
            (should (eq (buffer-local-value 'cursor-type app) 'bar))))
      (when-let* ((runtime (etaf-runtime-for-buffer app)))
        (etaf-unmount runtime))
      (kill-buffer app))))

(ert-deftest etaf-media-viewer-shows-audio-with-a-transport ()
  "An audio viewer shows the speaker stage, its total time and the caption."
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'audio :src "missing.ogg" :duration 90
                 :title "Voice message" :caption "Hello there"
                 :autoplay nil
                 :on-close (lambda () (setf (etaf-value open) nil))))))
            (should (string-match-p "Voice message" (buffer-string)))
            (should (string-match-p "0:00 / 1:30" (buffer-string)))
            (should (string-match-p "Hello there" (buffer-string))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-media-viewer-supports-audio-volume-and-playback-keys ()
  "MediaViewer accepts `:audio', `:volume', `:on-ended' and handles j/l and [/] keys."
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'audio :src "missing.ogg" :duration 90
                 :title "Audio clip" :autoplay nil
                 :audio t :volume 80 :on-ended #'ignore
                 :on-close (lambda () (setf (etaf-value open) nil))))))
            (should (string-match-p "0:00 / 1:30" (buffer-string)))
            (etaf-media-viewer-test--key "l")
            (should (string-match-p "0:10 / 1:30" (buffer-string)))
            (etaf-media-viewer-test--key "j")
            (should (string-match-p "0:00 / 1:30" (buffer-string)))
            (etaf-media-viewer-test--key "[")
            (etaf-media-viewer-test--key "]")
            (should (etaf-value open)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-media-viewer-supports-animation-kind-and-frame-controls ()
  "`etaf-media-viewer' supports `:kind 'animation' with SPC, ,/., s and gallery keys."
  (with-temp-buffer
    (let* ((open (etaf-ref t))
           (idx (etaf-ref 0))
           (frame-val 0)
           (playing-val t)
           (toggled 0)
           (stepped 0)
           (stepped-back 0))
      (unwind-protect
          (cl-letf (((symbol-function 'etaf-animated-image-toggle)
                     (lambda (_h)
                       (cl-incf toggled)
                       (setq playing-val (not playing-val))))
                    ((symbol-function 'etaf-animated-image-step)
                     (lambda (_h)
                       (cl-incf stepped)
                       (setq playing-val nil
                             frame-val (mod (1+ frame-val) 3))))
                    ((symbol-function 'etaf-animated-image-step-back)
                     (lambda (_h)
                       (cl-incf stepped-back)
                       (setq playing-val nil
                             frame-val (mod (1- frame-val) 3))))
                    ((symbol-function 'etaf-animated-image-state)
                     (lambda (_h)
                       (list :playing playing-val
                             :frame frame-val
                             :frame-count 3
                             :ended nil)))
                    ((symbol-function 'etaf-node)
                     (let ((orig (symbol-function 'etaf-node)))
                       (lambda (tag props children)
                         (if (eq tag 'etaf-animated-image)
                             (funcall orig 'box (list :width '(ch 20) :height '(lh 6))
                                      (list (funcall orig 'text nil '("ANIM"))))
                           (funcall orig tag props children))))))
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 90) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'animation :src "missing.gif"
                 :source-size '(160 . 120)
                 :title "demo.gif" :caption "Looping demo"
                 :on-close (lambda () (setf (etaf-value open) nil))
                 :on-previous (lambda () (etaf-update-value idx #'1-))
                 :on-next (lambda () (etaf-update-value idx #'1+))))))
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "demo\\.gif" text))
              (should (string-match-p "1 / 3" text))
              (should (string-match-p "Looping demo" text))
              (should-not (string-match-p "灯箱" text)))
            ;; SPC toggles, . steps forward, , steps back, s cycles speed.
            (etaf-media-viewer-test--key "SPC")
            (should (= toggled 1))
            (etaf-media-viewer-test--key ".")
            (should (= stepped 1))
            (should (string-match-p "2 / 3" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-media-viewer-test--key ",")
            (should (= stepped-back 1))
            (should (string-match-p "1 / 3" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-media-viewer-test--key "s")
            (should (string-match-p "1\\.25x" (buffer-substring-no-properties (point-min) (point-max))))
            ;; Arrow keys browse gallery on animations just like images.
            (etaf-media-viewer-test--key "<right>")
            (should (= (etaf-value idx) 1))
            (etaf-media-viewer-test--key "<left>")
            (should (= (etaf-value idx) 0)))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))))))

(ert-deftest etaf-media-card-renders-all-kinds-and-symmetric-keys ()
  "`etaf-media-card' renders modern hover player controls and 1A keys without `灯箱'."
  (with-temp-buffer
    (let* ((playing (etaf-ref nil))
           (viewer-opens nil)
           (toggles 0)
           (tmp-img (make-temp-file "etaf-card-" nil ".png"))
           (tmp-gif (make-temp-file "etaf-card-" nil ".gif"))
           (tmp-aud (make-temp-file "etaf-card-" nil ".mp3")))
      (unwind-protect
          (cl-letf (((symbol-function 'etaf-media-probe)
                     (lambda (src &key kind)
                       (list :kind (or kind
                                       (cond ((string-suffix-p ".gif" src) 'animation)
                                             ((string-suffix-p ".mp3" src) 'audio)
                                             ((string-suffix-p ".mp4" src) 'video)
                                             (t 'image)))
                             :source src
                             :remote (string-prefix-p "https://" src)
                             :exists (file-exists-p src)
                             :width 320 :height 180
                             :animated (string-suffix-p ".gif" src)
                             :duration 24
                             :playable t)))
                    ((symbol-function 'etaf-node)
                     (let ((orig (symbol-function 'etaf-node)))
                       (lambda (tag props children)
                         (if (memq tag '(etaf-video etaf-animated-image))
                             (funcall orig 'text nil
                                      (list (format "[MOCK-%s %s]"
                                                    (upcase (symbol-name tag))
                                                    (or (plist-get props :src) ""))))
                           (funcall orig tag props children))))))
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 84) :item-gap '(lh 1)
                (etaf-media-card
                 :src tmp-img :kind 'image :alt "Diagram"
                 :source-size '(320 . 180) :exists t
                 :on-open-viewer (lambda () (push 'image viewer-opens)))
                (etaf-media-card
                 :src tmp-gif :kind 'animation :alt "Demo GIF"
                 :source-size '(320 . 180) :exists t
                 :on-open-viewer (lambda () (push 'animation viewer-opens)))
                (etaf-media-card
                 :src "https://example.invalid/demo.mp4" :kind 'video :alt "Remote Clip"
                 :duration 24 :playable t
                 :playing playing
                 :on-toggle-play (lambda ()
                                   (cl-incf toggles)
                                   (etaf-update-value playing #'not))
                 :on-open-viewer-at (lambda (pos) (push (cons 'video pos) viewer-opens)))
                (etaf-media-card
                 :src tmp-aud :kind 'audio :alt "Voice Clip" :duration 4
                 :exists t :playable t)
                (etaf-media-card
                 :src "/nonexistent/missing.png" :kind 'image :alt "Missing"
                 :exists nil))))
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "Diagram" text))
              (should (string-match-p "GIF" text))
              (should (string-match-p "Demo GIF" text))
              (should (string-match-p "Remote Clip" text))
              (should (string-match-p "0:24" text))
              (should (string-match-p "Voice Clip" text))
              (should (string-match-p "Missing" text))
              ;; Never expose obsolete `灯箱' wording.
              (should-not (string-match-p "灯箱" text)))
            ;; Move point onto the remote video card: SPC toggles inline play, RET opens viewer.
            (goto-char (point-min))
            (should (search-forward "Remote Clip" nil t))
            (backward-char 2)
            (etaf-media-viewer-test--key "SPC")
            (should (= toggles 1))
            (should (etaf-value playing))
            ;; Hovering reveals player transport dock with expand button.
            (let ((help (get-text-property (point) 'help-echo)))
              (when (functionp help)
                (funcall help (selected-window) (current-buffer) (point))))
            ;; RET / f on video opens floating viewer carrying live position.
            (etaf-media-viewer-test--key "RET")
            (should (eq 'video (caar viewer-opens)))
            ;; Audio card starts and truly kills process on pause (never leaves ffplay alive).
            (let ((deleted nil)
                  (started 0)
                  (live t)
                  (fake-proc (make-symbol "fake-ffplay")))
              (cl-letf (((symbol-function 'executable-find)
                         (lambda (cmd &rest _)
                           (if (equal cmd "ffplay") "/usr/bin/ffplay" nil)))
                        ((symbol-function 'make-process)
                         (lambda (&rest plist)
                           (when-let* ((b (plist-get plist :buffer)))
                             (when (buffer-live-p b) (kill-buffer b)))
                           (cl-incf started)
                           (setq live t)
                           fake-proc))
                        ((symbol-function 'process-live-p)
                         (lambda (p) (and (eq p fake-proc) live)))
                        ((symbol-function 'delete-process)
                         (lambda (p)
                           (when (eq p fake-proc)
                             (setq live nil deleted (1+ (or deleted 0)))))))
                (goto-char (point-min))
                (should (search-forward "Voice Clip" nil t))
                (backward-char 2)
                (etaf-media-viewer-test--key "SPC")
                (should (= started 1))
                (should live)
                (etaf-media-viewer-test--key "SPC")
                (should-not live)
                (should (eql deleted 1))))
            ;; Configurable frame/audio padding variables mount cleanly with valid values.
            (should (= etaf-media-card-frame-padding 2))
            (should (equal etaf-media-card-audio-padding '((px 8) (ch 2))))
            (let ((etaf-media-card-frame-padding 4)
                  (etaf-media-card-audio-padding '((px 8) (ch 3))))
              (dolist (pad '(0 2 6))
                (let ((pad-buf (generate-new-buffer " *pad-card*")))
                  (unwind-protect
                      (progn
                        (etaf-mount
                         pad-buf
                         (etaf-view
                          (column :width '(ch 60)
                            (etaf-media-card :src tmp-img :kind 'image :alt "Padded"
                                             :source-size '(320 . 180) :exists t
                                             :frame-padding pad)
                            (etaf-media-card :src tmp-aud :kind 'audio :alt "Audio Pad"
                                             :duration 4 :exists t :playable t))))
                        (with-current-buffer pad-buf
                          (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
                            (should (string-match-p "Padded" txt))
                            (should (string-match-p "Audio Pad" txt)))))
                    (when-let* ((rt (etaf-runtime-for-buffer pad-buf)))
                      (etaf-unmount rt))
                    (when (buffer-live-p pad-buf) (kill-buffer pad-buf))))))
            ;; Invalid kind or negative `:frame-padding' signals component call error.
            (let ((bad-buf-1 (generate-new-buffer " *invalid-card*")))
              (unwind-protect
                  (should-error
                   (etaf-mount
                    bad-buf-1
                    (etaf-view (etaf-media-card :src "x" :kind 'bogus)))
                   :type 'etaf-component-call-error)
                (when (buffer-live-p bad-buf-1) (kill-buffer bad-buf-1))))
            (let ((bad-buf-2 (generate-new-buffer " *invalid-card*")))
              (unwind-protect
                  (should-error
                   (etaf-mount
                    bad-buf-2
                    (etaf-view (etaf-media-card :src tmp-img :kind 'image :frame-padding -1)))
                   :type 'etaf-component-call-error)
                (when (buffer-live-p bad-buf-2) (kill-buffer bad-buf-2)))))
        (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount runtime))
        (dolist (f (list tmp-img tmp-gif tmp-aud))
          (when (file-exists-p f) (delete-file f)))))))

(ert-deftest etaf-media-viewer-zoom-and-media-open-folder ()
  "`etaf-media-viewer' supports image zoom keys and `etaf-media-open' browses a folder."
  (let* ((dir (make-temp-file "etaf-media-open-" t))
         (img1 (expand-file-name "01-alpha.png" dir))
         (img2 (expand-file-name "02-beta.png" dir))
         (etaf-media-use-posframe nil)
         (opened-buf nil))
    (unwind-protect
        (progn
          (write-region "fake" nil img1 nil 'silent)
          (write-region "fake" nil img2 nil 'silent)
          (setq opened-buf (etaf-media-open img1))
          (should (buffer-live-p opened-buf))
          (with-current-buffer opened-buf
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "01-alpha\\.png" text))
              (should (string-match-p "1 / 2" text))
              (should (string-match-p "适配" text)))
            ;; Zoom to 100% (`1'), step zoom in (`+'), reset to fit (`0').
            (etaf-media-viewer-test--key "1")
            (should (string-match-p "100%" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-media-viewer-test--key "+")
            (should (string-match-p "125%" (buffer-substring-no-properties (point-min) (point-max))))
            (etaf-media-viewer-test--key "0")
            (should (string-match-p "适配" (buffer-substring-no-properties (point-min) (point-max))))
            ;; Navigate to sibling media file via right arrow.
            (etaf-media-viewer-test--key "<right>")
            (let ((text (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "02-beta\\.png" text))
              (should (string-match-p "2 / 2" text)))
            ;; Close with `q'.
            (etaf-media-viewer-test--key "q"))
          (should-not (buffer-live-p opened-buf)))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(etaf-define-component etaf-media-viewer-test--themed-viewer (&key open theme)
  "Mount `etaf-media-viewer' under an explicit THEME."
  :setup (etaf-theme-provide theme)
  :render
  (etaf-view
   (column :width '(ch 80) :height '(lh 24)
     (etaf-media-viewer
      :open open :kind 'image
      :src '(image :type svg :data "<svg/>")
      :title "Light Check"
      :on-close (lambda () (setf (etaf-value open) nil))))))

(defun etaf-media-viewer-test--viewer-title-bg ()
  "Return the rendered `:background' hex string at `Light Check' in current buffer."
  (save-excursion
    (goto-char (point-min))
    (when (search-forward "Light Check" nil t)
      (etaf-media-viewer-test--face-attr
       (get-text-property (match-beginning 0) 'face)
       :background))))

(ert-deftest etaf-media-viewer-follows-active-theme-and-toggles ()
  "`etaf-media-viewer' follows active light/dark themes by default and toggles via `t'."
  (should (eq etaf-media-viewer-theme 'auto))
  (let* ((light-theme (etaf-theme-tokens '(:bg "#FFFFFF" :fg "#1C2128" :accent "#2F6FE4")))
         (dark-theme (etaf-theme-tokens '(:bg "#283237" :fg "#E8ECF1" :accent "#5AA7D6")))
         (etaf-media-use-posframe nil))
    (cl-flet ((mount-check (theme mode expected-btn light-surface-p)
                (with-temp-buffer
                  (let ((etaf-media-viewer-theme mode)
                        (open (etaf-ref t)))
                    (unwind-protect
                        (progn
                          (etaf-mount
                           (current-buffer)
                           (etaf-view
                            (etaf-media-viewer-test--themed-viewer
                             :open open :theme theme)))
                          (let ((txt (buffer-substring-no-properties (point-min) (point-max)))
                                (bg (etaf-media-viewer-test--viewer-title-bg)))
                            (should (string-match-p "Light Check" txt))
                            (should (string-match-p expected-btn txt))
                            (should (stringp bg))
                            (if light-surface-p
                                (should (> (etaf-color-contrast bg "#000000") 10.0))
                              (should (> (etaf-color-contrast bg "#FFFFFF") 10.0)))))
                      (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                        (etaf-unmount rt)))))))
      (mount-check light-theme 'auto "暗底" t)
      (mount-check dark-theme 'auto "浅底" nil)
      (mount-check light-theme 'dark "浅底" nil)
      (mount-check dark-theme 'light "暗底" t))
    ;; Mounted viewer under a light theme renders light surface and flips live on `t'.
    (with-temp-buffer
      (let ((etaf-media-viewer-theme 'auto)
            (open (etaf-ref t)))
        (unwind-protect
            (progn
              (etaf-mount
               (current-buffer)
               (etaf-view
                (etaf-media-viewer-test--themed-viewer
                 :open open :theme light-theme)))
              (let ((bg1 (etaf-media-viewer-test--viewer-title-bg)))
                (should (string-match-p "暗底" (buffer-substring-no-properties (point-min) (point-max))))
                (should (> (etaf-color-contrast bg1 "#000000") 10.0))
                (etaf-media-viewer-test--key "t")
                (let ((bg2 (etaf-media-viewer-test--viewer-title-bg)))
                  (should (string-match-p "浅底" (buffer-substring-no-properties (point-min) (point-max))))
                  (should (> (etaf-color-contrast bg2 "#FFFFFF") 10.0))
                  (should-not (equal bg1 bg2)))
                (etaf-media-viewer-test--key "t")
                (should (string-match-p "暗底" (buffer-substring-no-properties (point-min) (point-max))))
                (should (equal (etaf-media-viewer-test--viewer-title-bg) bg1))))
          (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
            (etaf-unmount rt)))))))

(ert-deftest etaf-media-viewer-audio-card-wraps-full-title-with-padding ()
  "`etaf-media-viewer' audio stage renders a padded card without truncating long titles."
  (let* ((dir (make-temp-file "etaf-audio-stage-" t))
         (mp3 (expand-file-name "White Cherry Blossom (Full Acoustic Edition).mp3" dir))
         (etaf-media-use-posframe nil)
         (long-title "하얀 벚꽃잎이 불어오는 날 (White Cherry Blossom Full Edition)")
         (open (etaf-ref t)))
    (unwind-protect
        (progn
          (write-region "fake-mp3" nil mp3 nil 'silent)
          (with-temp-buffer
            (unwind-protect
                (progn
                  (etaf-mount
                   (current-buffer)
                   (etaf-view
                    (column :width '(ch 96) :height '(lh 26)
                      (etaf-media-viewer
                       :open open :kind 'audio :src mp3
                       :title long-title
                       :caption "5.5 MB  ·  its okay to be sad"
                       :duration 355 :autoplay nil
                       :on-close (lambda () (setf (etaf-value open) nil))))))
                  (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
                    ;; Every word of the long multilingual title appears intact (no mid-word clip).
                    (should (string-match-p "하얀" txt))
                    (should (string-match-p "벚꽃잎이" txt))
                    (should (string-match-p "White" txt))
                    (should (string-match-p "Cherry" txt))
                    (should (string-match-p "Blossom" txt))
                    (should (string-match-p "Edition" txt))
                    (should (string-match-p "已暂停" txt))
                    (should (string-match-p "5\\.5 MB" txt))
                    (should (string-match-p "0:00 / 5:55" txt))
                    ;; Title sits inside the centered padded card (well right of left edge).
                    (let ((stage-title-line
                           (cl-find-if (lambda (l) (string-match-p "하얀" l))
                                       (nthcdr 3 (split-string txt "\n")))))
                      (should stage-title-line)
                      (should (>= (string-match "하얀" stage-title-line) 8)))))
              (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                (etaf-unmount rt)))))
      (delete-directory dir t))))

(ert-deftest etaf-media-viewer-switches-audio-process-on-track-change ()
  "Switching tracks in `etaf-media-open' stops the previous ffplay and starts the new track."
  (let* ((dir (make-temp-file "etaf-audio-switch-" t))
         (a1 (expand-file-name "01-first.mp3" dir))
         (a2 (expand-file-name "02-second.mp3" dir))
         (img (expand-file-name "03-cover.png" dir))
         (etaf-media-use-posframe nil)
         (opened-buf nil)
         (launched nil)
         (live-procs nil)
         (killed nil)
         (counter 0))
    (unwind-protect
        (progn
          (write-region "fake-1" nil a1 nil 'silent)
          (write-region "fake-2" nil a2 nil 'silent)
          (write-region "fake-img" nil img nil 'silent)
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (cmd &rest _)
                       (when (equal cmd "ffplay") "/usr/bin/ffplay")))
                    ((symbol-function 'make-process)
                     (lambda (&rest plist)
                       (when-let* ((b (plist-get plist :buffer)))
                         (when (buffer-live-p b) (kill-buffer b)))
                       (let* ((cmd (plist-get plist :command))
                              (src (car (last cmd)))
                              (ss (cadr (member "-ss" cmd)))
                              (proc (make-symbol (format "fake-ffplay-%d" (cl-incf counter)))))
                         (push (list proc src ss) launched)
                         (push proc live-procs)
                         proc)))
                    ((symbol-function 'process-live-p)
                     (lambda (p) (and (memq p live-procs) t)))
                    ((symbol-function 'delete-process)
                     (lambda (p)
                       (when (memq p live-procs)
                         (setq live-procs (delq p live-procs))
                         (push p killed)))))
            (setq opened-buf (etaf-media-open a1))
            (should (buffer-live-p opened-buf))
            ;; 1. Track 1 starts immediately.
            (should (= (length launched) 1))
            (should (equal (nth 1 (car launched)) a1))
            (should (= (length live-procs) 1))
            (let ((p1 (car (car launched))))
              (with-current-buffer opened-buf
                ;; 2. Switch to Track 2: kills Track 1 and starts Track 2 from 0.000.
                (etaf-media-viewer-test--key "<right>")
                (should (memq p1 killed))
                (should (= (length launched) 2))
                (should (equal (nth 1 (car launched)) a2))
                (should (equal (nth 2 (car launched)) "0.000"))
                (should (= (length live-procs) 1))
                (should (string-match-p "02-second"
                                        (buffer-substring-no-properties (point-min) (point-max))))
                (let ((p2 (car (car launched))))
                  ;; 3. Toggling theme on same track does NOT interrupt playback.
                  (etaf-media-viewer-test--key "t")
                  (should (= (length launched) 2))
                  (should (memq p2 live-procs))
                  ;; 4. Switch from audio to image: kills Track 2 and starts nothing.
                  (etaf-media-viewer-test--key "<right>")
                  (should (memq p2 killed))
                  (should (null live-procs))
                  (should (= (length launched) 2))
                  ;; 5. Switch back from image to Track 2: resumes autoplay of Track 2.
                  (etaf-media-viewer-test--key "<left>")
                  (should (= (length launched) 3))
                  (should (equal (nth 1 (car launched)) a2))
                  (should (= (length live-procs) 1))
                  ;; 6. Closing kills the active audio process cleanly.
                  (etaf-media-viewer-test--key "q")))
              (should (null live-procs)))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(ert-deftest etaf-media-viewer-opens-video-player-with-single-source-arg ()
  "Header `在视频播放器打开' button closes viewer and invokes `etaf-media-open-video-function'."
  (let* ((dir (make-temp-file "etaf-video-handoff-" t))
         (vid (expand-file-name "clip.mp4" dir))
         (etaf-media-use-posframe nil)
         (opened-buf nil)
         (player-calls nil)
         (etaf-media-open-video-function
          (lambda (source)
            (push source player-calls))))
    (unwind-protect
        (progn
          (write-region "fake-mp4" nil vid nil 'silent)
          (cl-letf (((symbol-function 'etaf-node)
                     (let ((orig (symbol-function 'etaf-node)))
                       (lambda (tag props children)
                         (if (eq tag 'etaf-video)
                             (funcall orig 'box (list :width '(ch 20) :height '(lh 6))
                                      (list (funcall orig 'text nil '("VIDEO"))))
                           (funcall orig tag props children))))))
            (setq opened-buf (etaf-media-open vid))
            (should (buffer-live-p opened-buf))
            (with-current-buffer opened-buf
              (let* ((rt (etaf-runtime-for-buffer opened-buf))
                     (btn (etaf-media-viewer-test--control rt "在视频播放器打开")))
                (should btn)
                (etaf-dispatch-event rt btn 'press)))
            (should-not (buffer-live-p opened-buf))
            (should (= (length player-calls) 1))
            (should (equal (car player-calls) vid))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(ert-deftest etaf-media-viewer-static-image-skips-poll-timer ()
  "`etaf-media-viewer' runs zero poll timers while viewing a static image or paused audio."
  (let* ((dir (make-temp-file "etaf-viewer-idle-timer-" t))
         (img (expand-file-name "01-photo.png" dir))
         (aud (expand-file-name "02-track.mp3" dir))
         (etaf-media-use-posframe nil)
         (opened-buf nil)
         (live-procs nil)
         (counter 0))
    (unwind-protect
        (progn
          (write-region "fake-png" nil img nil 'silent)
          (write-region "fake-mp3" nil aud nil 'silent)
          (cl-letf (((symbol-function 'executable-find)
                     (lambda (cmd &rest _)
                       (when (equal cmd "ffplay") "/usr/bin/ffplay")))
                    ((symbol-function 'make-process)
                     (lambda (&rest plist)
                       (when-let* ((b (plist-get plist :buffer)))
                         (when (buffer-live-p b) (kill-buffer b)))
                       (let ((proc (make-symbol (format "fake-idle-ffplay-%d" (cl-incf counter)))))
                         (push proc live-procs)
                         proc)))
                    ((symbol-function 'process-live-p)
                     (lambda (p) (and (memq p live-procs) t)))
                    ((symbol-function 'delete-process)
                     (lambda (p) (setq live-procs (delq p live-procs)))))
            (let ((before (copy-sequence timer-list)))
              (setq opened-buf (etaf-media-open img))
              (should (buffer-live-p opened-buf))
              ;; Static image viewer adds zero background poll timers.
              (should (= (length (cl-set-difference timer-list before :test #'eq)) 0))
              (with-current-buffer opened-buf
                ;; Switching to playing audio activates one poll timer.
                (etaf-media-viewer-test--key "<right>")
                (should (= (length (cl-set-difference timer-list before :test #'eq)) 1))
                ;; Pausing audio cancels the poll timer immediately.
                (etaf-media-viewer-test--key "SPC")
                (should (= (length (cl-set-difference timer-list before :test #'eq)) 0))
                ;; Switching back to static image keeps zero timers.
                (etaf-media-viewer-test--key "<left>")
                (should (= (length (cl-set-difference timer-list before :test #'eq)) 0))
                (etaf-media-viewer-test--key "q"))
              (should (= (length (cl-set-difference timer-list before :test #'eq)) 0)))))
      (when (and opened-buf (buffer-live-p opened-buf))
        (when-let* ((rt (etaf-runtime-for-buffer opened-buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer opened-buf))
      (delete-directory dir t))))

(ert-deftest etaf-media-card-honors-animation-autoplay-default ()
  "`etaf-media-card' respects `etaf-media-autoplay-animations'."
  (let* ((dir (make-temp-file "etaf-card-autoplay-" t))
         (gif (expand-file-name "demo.gif" dir))
         (buf (generate-new-buffer " *etaf-card-autoplay*"))
         (captured-autoplay 'unset)
         (etaf-media-autoplay-animations nil))
    (unwind-protect
        (progn
          (write-region "GIF89a" nil gif nil 'silent)
          (cl-letf (((symbol-function 'etaf-media-probe)
                     (lambda (path &rest _)
                       (list :kind 'animation :source path :exists t
                             :width 160 :height 90 :animated t
                             :frame-count 8 :playable t)))
                    ((symbol-function 'etaf-media-fit-grid)
                     (lambda (_px _mc _mr &rest _) (cons 20 8)))
                    ((symbol-function 'etaf-display-capabilities)
                     (lambda (&rest _) (list :tier 'graphic :graphic t :pixels t)))
                    ((symbol-function 'etaf-node)
                     (let ((orig (symbol-function 'etaf-node)))
                       (lambda (tag props children)
                         (when (eq tag 'etaf-animated-image)
                           (setq captured-autoplay (plist-get props :autoplay)))
                         (if (eq tag 'etaf-animated-image)
                             (funcall orig 'box (list :width '(ch 20) :height '(lh 4))
                                      (list (funcall orig 'text nil '("ANIM"))))
                           (funcall orig tag props children))))))
            (etaf-mount
             buf
             (etaf-view
              (etaf-media-card :src gif :caption "Demo GIF"))
             (list :viewport-width 640 :viewport-height 24))
            (should (null captured-autoplay))
            (with-current-buffer buf
              (should (string-match-p "GIF ⏸" (buffer-string))))))
      (when (buffer-live-p buf)
        (when-let* ((rt (etaf-runtime-for-buffer buf)))
          (ignore-errors (etaf-unmount rt)))
        (kill-buffer buf))
      (delete-directory dir t))))

(ert-deftest etaf-media-viewer-projects-via-child-frame-portal-host ()
  "`etaf-media-viewer' delegates graphical lightboxes to the `child-frame' Portal host."
  (let ((parent-buf (generate-new-buffer " *media-portal-parent*"))
        (portal-buf (generate-new-buffer " *media-portal-child*"))
        (prev-host (etaf-portal-host 'child-frame))
        (open (etaf-ref nil))
        (opened-specs nil)
        (closed-count 0)
        (saved-buf (current-buffer)))
    (unwind-protect
        (with-current-buffer parent-buf
          (etaf-portal-register-host
           'child-frame
           (lambda (spec)
             (push spec opened-specs)
             (etaf-mount portal-buf (plist-get spec :view)
                         (list :viewport-width (or (plist-get spec :width-px) 640)
                               :viewport-height 24))
             (list :close (lambda ()
                            (cl-incf closed-count)
                            (when-let* ((rt (etaf-runtime-for-buffer portal-buf)))
                              (etaf-unmount rt))))))
          (let ((etaf-media-use-posframe t))
            (cl-letf (((symbol-function 'display-graphic-p) (lambda (&optional _) t))
                      ((symbol-function 'get-buffer-window)
                       (lambda (buf &optional _)
                         (when (eq buf parent-buf) (selected-window)))))
              (let ((noninteractive nil))
                (etaf-mount
                 parent-buf
                 (etaf-view
                  (column :width '(ch 80) :height '(lh 24)
                    (etaf-media-viewer
                     :open open :src "missing.png" :source-size '(400 . 300)
                     :title "Portal Photo"
                     :on-close (lambda () (setf (etaf-value open) nil))))))
                (setf (etaf-value open) t)
                (should (= (length opened-specs) 1))
                (with-current-buffer portal-buf
                  (should (string-match-p "Portal Photo" (buffer-string))))
                (setf (etaf-value open) nil)
                (should (= closed-count 1))))))
      (etaf-portal-register-host 'child-frame prev-host)
      (when-let* ((rt (etaf-runtime-for-buffer portal-buf))) (etaf-unmount rt))
      (when-let* ((rt (etaf-runtime-for-buffer parent-buf))) (etaf-unmount rt))
      (when (buffer-live-p portal-buf) (kill-buffer portal-buf))
      (when (buffer-live-p parent-buf) (kill-buffer parent-buf))
      (when (buffer-live-p saved-buf) (set-buffer saved-buf)))))

(ert-deftest etaf-media-probe-webp-vp8-validates-start-code ()
  "Lossy WebP `VP8 ' probing requires a keyframe and the 0x9d 0x01 0x2a start code."
  (let* ((dir (make-temp-file "etaf-webp-vp8-" t))
         (valid (expand-file-name "valid.webp" dir))
         (bad-code (expand-file-name "bad-code.webp" dir))
         (interframe (expand-file-name "interframe.webp" dir))
         (write-vp8
          (lambda (path tag0 s0 s1 s2 w h)
            (let ((coding-system-for-write 'no-conversion))
              (with-temp-file path
                (set-buffer-multibyte nil)
                (insert "RIFF" (unibyte-string 22 0 0 0) "WEBP" "VP8 "
                        (unibyte-string 10 0 0 0)
                        (unibyte-string tag0 0 0 s0 s1 s2
                                        (logand w #xff) (ash w -8)
                                        (logand h #xff) (ash h -8))))))))
    (unwind-protect
        (progn
          (funcall write-vp8 valid 0 #x9d #x01 #x2a 320 240)
          (funcall write-vp8 bad-code 0 #x00 #x01 #x2a 320 240)
          (funcall write-vp8 interframe 1 #x9d #x01 #x2a 320 240)
          (let ((ok (etaf-media-probe valid))
                (bad (etaf-media-probe bad-code))
                (non-kf (etaf-media-probe interframe)))
            (should (eq (plist-get ok :kind) 'image))
            (should (= (plist-get ok :width) 320))
            (should (= (plist-get ok :height) 240))
            (should-not (plist-get bad :width))
            (should-not (plist-get bad :height))
            (should-not (plist-get non-kf :width))
            (should-not (plist-get non-kf :height))))
      (delete-directory dir t))))

(ert-deftest etaf-media-headless-scrubber-and-controls-hook ()
  "Headless scrubber responds to keyboard navigation and honors `:controls' hooks."
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'audio :src "missing.ogg" :duration 100
                 :title "Track" :autoplay nil
                 :on-close (lambda () (setf (etaf-value open) nil))))))
            (let* ((rt (etaf-runtime-for-buffer (current-buffer)))
                   (slider (etaf-media-viewer-test--control rt "定位")))
              (should slider)
              (etaf-focus rt slider)
              (etaf-media-viewer-test--key "<right>")
              (should (string-match-p "0:05 / 1:40" (buffer-string)))
              (etaf-media-viewer-test--key "<end>")
              (should (string-match-p "1:40 / 1:40" (buffer-string)))
              (etaf-media-viewer-test--key "<home>")
              (should (string-match-p "0:00 / 1:40" (buffer-string)))))
        (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount rt)))))
  (with-temp-buffer
    (let ((open (etaf-ref t)))
      (unwind-protect
          (progn
            (etaf-mount
             (current-buffer)
             (etaf-view
              (column :width '(ch 80) :height '(lh 24)
                (etaf-media-viewer
                 :open open :kind 'audio :src "missing.ogg" :duration 60
                 :title "Custom" :autoplay nil
                 :controls (list :icon (lambda (_p) (etaf-view (text "HK-I")))
                                 :scrubber (lambda (_p) (etaf-view (text "HK-S"))))
                 :on-close (lambda () (setf (etaf-value open) nil))))))
            (let ((txt (buffer-substring-no-properties (point-min) (point-max))))
              (should (string-match-p "HK-I" txt))
              (should (string-match-p "HK-S" txt))))
        (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
          (etaf-unmount rt))))))

(ert-deftest etaf-media-card-and-viewer-probe-only-outside-render ()
  "Re-rendering `etaf-media-card' or `etaf-media-viewer' does not re-probe media."
  (let* ((dir (make-temp-file "etaf-purity-" t))
         (img (expand-file-name "sample.png" dir))
         (probe-calls 0)
         (caption-ref (etaf-ref "Initial")))
    (unwind-protect
        (progn
          (write-region "fake-png" nil img nil 'silent)
          (cl-letf (((symbol-function 'etaf-media-probe)
                     (lambda (src &rest _args)
                       (cl-incf probe-calls)
                       (list :kind 'image :source src :exists t
                             :width 200 :height 100 :animated nil :playable nil))))
            (with-temp-buffer
              (unwind-protect
                  (progn
                    (etaf-mount
                     (current-buffer)
                     (etaf-view
                      (column :width '(ch 80)
                        (etaf-media-card :src img :caption (etaf-value caption-ref)))))
                    (should (= probe-calls 1))
                    ;; Changing an unrelated prop triggers :render, NOT probing.
                    (setf (etaf-value caption-ref) "Updated")
                    (should (= probe-calls 1))
                    (should (string-match-p "Updated" (buffer-string))))
                (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                  (etaf-unmount rt))))
            (setq probe-calls 0)
            (with-temp-buffer
              (let ((open (etaf-ref t)))
                (unwind-protect
                    (progn
                      (etaf-mount
                       (current-buffer)
                       (etaf-view
                        (column :width '(ch 80) :height '(lh 24)
                          (etaf-media-viewer
                           :open open :kind 'image :src img :title "Purity"
                           :on-close (lambda () (setf (etaf-value open) nil))))))
                      (should (= probe-calls 1))
                      ;; Toggling theme or zooming re-renders without re-probing.
                      (etaf-media-viewer-test--key "t")
                      (etaf-media-viewer-test--key "1")
                      (etaf-media-viewer-test--key "0")
                      (should (= probe-calls 1)))
                  (when-let* ((rt (etaf-runtime-for-buffer (current-buffer))))
                    (etaf-unmount rt)))))))
      (delete-directory dir t))))

(provide 'etaf-media-viewer-tests)
;;; etaf-media-viewer-tests.el ends here
