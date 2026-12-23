;;; etaf-media-browser.el --- Media viewer portal and standalone browser -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Child-frame portal projection (`etaf-media--viewer-portal'), public
;; `etaf-media-viewer' Component, and standalone gallery browser
;; (`etaf-media-open').

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media-probe)
(require 'etaf-media-artwork)
(require 'etaf-media-viewer-theme)
(require 'etaf-media-viewer)

(declare-function dired-get-filename "dired" (&optional localp no-error-if-not-filep))

(etaf-define-component etaf-media--portal-root (&key state theme-ref appearance-ref)
  "Root Component mounted inside a floating child-frame media viewer."
  :setup
  (progn
    (etaf-theme-provide theme-ref)
    (when appearance-ref
      (etaf-appearance-provide appearance-ref)))
  :render
  (let ((spec (etaf-value state)))
    (when spec
      (etaf-node
       'etaf-media--viewer-open
       (list :kind (plist-get spec :kind)
             :src (plist-get spec :src)
             :source-size (plist-get spec :source-size)
             :title (plist-get spec :title)
             :subtitle (plist-get spec :subtitle)
             :caption (plist-get spec :caption)
             :duration (plist-get spec :duration)
             :on-close (plist-get spec :on-close)
             :on-previous (plist-get spec :on-previous)
             :on-next (plist-get spec :on-next)
             :on-ended (plist-get spec :on-ended)
             :on-open-player (plist-get spec :on-open-player)
             :autoplay (plist-get spec :autoplay)
             :loop (plist-get spec :loop)
             :audio (plist-get spec :audio)
             :volume (plist-get spec :volume)
             :start-position (plist-get spec :start-position)
             :host-theme (plist-get spec :host-theme)
             :controls (plist-get spec :controls)
             :in-portal t)
       (plist-get spec :slots)))))

(defun etaf-media--portal-view (state theme-ref appearance-ref)
  "Return a zero-argument View builder for a floating child-frame viewer."
  (lambda ()
    (etaf-node 'etaf-media--portal-root
               (list :state state
                     :theme-ref theme-ref
                     :appearance-ref appearance-ref)
               nil)))

(defun etaf-media--open-in-host
    (host-fn key parent-buf win theme-ref appearance-ref view-fn on-close)
  "Open a centered floating media viewer via child-frame portal HOST-FN."
  (let* ((edges (window-inside-pixel-edges win))
         (ow (max 320 (- (nth 2 edges) (nth 0 edges))))
         (oh-rows (max 14 (window-body-height win)))
         (req-w (max 480 (floor (* ow 0.88))))
         (req-h (max 14 (floor (* oh-rows 0.86)))))
    (funcall host-fn
             (list :key key
                   :parent-buffer parent-buf
                   :parent-window win
                   :panel 'panel
                   :title nil
                   :width-px req-w
                   :height-rows req-h
                   :max-height-rows req-h
                   :theme theme-ref
                   :appearance appearance-ref
                   :view view-fn
                   :on-close on-close))))

(defun etaf-media--portal-handle-live-p (handle)
  "Return non-nil when portal HANDLE is still mounted."
  (and handle
       (let ((rt-fn (plist-get handle :runtime-fn)))
         (or (not (functionp rt-fn)) (funcall rt-fn)))))

(defun etaf-media--portal-sync (st spec)
  "Synchronize portal state plist ST with SPEC, opening or updating the host."
  (when (and (plist-get st :mounted) spec (not (plist-get st :closing)))
    (if (plist-get st :opening)
        (plist-put st :dirty t)
      (let ((portal-theme (plist-get st :theme-ref))
            (portal-app (plist-get st :appearance-ref))
            (theme-plist (plist-get spec :theme))
            (appearance (or (plist-get spec :appearance) 'dark))
            (theme-changed nil))
        (unless (equal theme-plist (etaf-value portal-theme))
          (setf (etaf-value portal-theme) theme-plist)
          (setq theme-changed t))
        (unless (eq appearance (etaf-value portal-app))
          (setf (etaf-value portal-app) appearance)
          (setq theme-changed t))
        (setf (etaf-value (plist-get st :state-ref)) spec)
        (if (etaf-media--portal-handle-live-p (plist-get st :handle))
            (when theme-changed
              (when-let* ((upd (plist-get (plist-get st :handle) :update))
                          ((functionp upd)))
                (funcall upd nil)))
          (plist-put st :handle nil)
          (let* ((buffer (plist-get st :buffer))
                 (saved-win (plist-get st :saved-win))
                 (win (or (and (window-live-p saved-win)
                               (eq (window-buffer saved-win) buffer)
                               saved-win)
                          (get-buffer-window buffer t)))
                 (host-fn (etaf-media--child-frame-host)))
            (when (and host-fn win)
              (plist-put st :opening t)
              (unwind-protect
                  (let ((handle
                         (etaf-media--open-in-host
                          host-fn (plist-get st :key) buffer win
                          portal-theme portal-app
                          (etaf-media--portal-view
                           (plist-get st :state-ref) portal-theme portal-app)
                          (plist-get spec :on-close))))
                    (when handle
                      (if (and (plist-get st :mounted) (not (plist-get st :closing)))
                          (plist-put st :handle handle)
                        (when-let* ((cf (plist-get handle :close)) ((functionp cf)))
                          (funcall cf)))))
                (plist-put st :opening nil))
              (when (plist-get st :dirty)
                (plist-put st :dirty nil)
                (etaf-next-tick
                 (lambda ()
                   (etaf-media--portal-sync st (car (plist-get st :spec-box)))))))))))))

(etaf-define-component etaf-media--viewer-portal
    (&key kind src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player autoplay (loop :default)
          audio volume start-position controls)
  "Project `etaf-media-viewer' into a centered child-frame portal."
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (saved-win (and (buffer-live-p buffer)
                   (or (and (eq (window-buffer (selected-window)) buffer)
                            (selected-window))
                       (get-buffer-window buffer t))))
   (saved-point (when (buffer-live-p buffer)
                  (with-current-buffer buffer (point))))
   (saved-win-start (when (window-live-p saved-win)
                      (window-start saved-win)))
   (spec-box (list nil))
   (st (list :key (intern (format "etaf-media-viewer-%d"
                                  (cl-incf etaf-media--portal-counter)))
             :buffer buffer
             :saved-win saved-win
             :spec-box spec-box
             :state-ref (etaf-ref nil :name 'etaf-media-portal-state)
             :theme-ref (etaf-ref nil :name 'etaf-media-portal-theme)
             :appearance-ref (etaf-ref 'dark :name 'etaf-media-portal-appearance)
             :mounted nil :handle nil :opening nil :dirty nil :closing nil)))
  :setup
  (progn
    (etaf-on-mounted
     (lambda ()
       (plist-put st :mounted t)
       (etaf-media--portal-sync st (car spec-box))))
    (etaf-on-updated
     (lambda () (etaf-media--portal-sync st (car spec-box))))
    (etaf-on-unmounted
     (lambda ()
       (plist-put st :mounted nil)
       (plist-put st :closing t)
       (when-let* ((h (plist-get st :handle)))
         (plist-put st :handle nil)
         (when-let* ((cf (plist-get h :close)) ((functionp cf)))
           (funcall cf)))
       (etaf-media--restore-window-state buffer saved-win saved-point saved-win-start)
       (etaf-next-tick
        (lambda ()
          (etaf-media--restore-window-state
           buffer saved-win saved-point saved-win-start))))))
  :render
  (let* ((inherited (etaf-media--current-theme-plist))
         (accent (or (etaf-media--resolve-theme-token
                      inherited (etaf-media--style-token :ui-accent))
                     "#3B82F6"))
         (palette (etaf-media--resolve-palette inherited))
         (viewer-theme (etaf-media--theme-plist palette accent)))
    (setcar spec-box
            (list :kind kind :src src :source-size source-size
                  :title title :subtitle subtitle :caption caption
                  :duration duration :on-close on-close
                  :on-previous on-previous :on-next on-next
                  :on-ended on-ended :on-open-player on-open-player
                  :autoplay autoplay :loop loop :audio audio
                  :volume volume :start-position start-position
                  :controls controls
                  :slots (etaf-current-slot 'default)
                  :host-theme inherited
                  :theme viewer-theme
                  :appearance (or (plist-get palette :appearance) 'dark)))
    nil))

(etaf-define-component etaf-media-viewer
    (&key open (kind 'image) src source-size title subtitle caption duration on-close
          on-previous on-next on-ended on-open-player (autoplay t) (loop :default)
          (audio :default) volume start-position controls)
  "Show SRC of KIND in a controlled floating viewer over the application."
  :validate
  (progn
    (etaf-check-prop :kind kind (memq kind '(image animation video audio))
                     "image, animation, video or audio")
    (etaf-check-prop :duration duration
                     (or (null duration) (and (numberp duration) (>= duration 0)))
                     "nil or non-negative seconds")
    (etaf-check-prop :start-position start-position
                     (or (null start-position) (and (numberp start-position) (>= start-position 0)))
                     "nil or non-negative seconds")
    (etaf-check-prop :on-close on-close (functionp on-close) "a function")
    (etaf-check-prop :on-previous on-previous
                     (or (null on-previous) (functionp on-previous)) "a function or nil")
    (etaf-check-prop :on-next on-next
                     (or (null on-next) (functionp on-next)) "a function or nil")
    (etaf-check-prop :on-ended on-ended
                     (or (null on-ended) (functionp on-ended)) "a function or nil")
    (etaf-check-prop :on-open-player on-open-player
                     (or (null on-open-player) (functionp on-open-player)) "a function or nil")
    (etaf-check-prop :volume volume
                     (or (null volume) (and (numberp volume) (<= 0 volume 100)))
                     "nil or a number between 0 and 100")
    (etaf-check-prop :source-size source-size
                     (or (null source-size)
                         (and (consp source-size)
                              (natnump (car source-size)) (natnump (cdr source-size))
                              (> (car source-size) 0) (> (cdr source-size) 0)))
                     "nil or (WIDTH . HEIGHT) in pixels")
    (etaf-check-prop :title title (or (null title) (stringp title)) "a string or nil")
    (etaf-check-prop :subtitle subtitle (or (null subtitle) (stringp subtitle))
                     "a string or nil")
    (etaf-check-prop :caption caption (or (null caption) (stringp caption))
                     "a string or nil"))
  :render
  (when (etaf-media--reactive-value open)
    (let ((use-portal (and (etaf-media--child-frame-host) t)))
      (etaf-node (if use-portal 'etaf-media--viewer-portal 'etaf-media--viewer-open)
                 (list :kind kind :src src :source-size source-size :title title
                       :subtitle subtitle :caption caption :duration duration
                       :on-close on-close :on-previous on-previous :on-next on-next
                       :on-ended on-ended :on-open-player on-open-player
                       :autoplay autoplay :loop loop :audio audio :volume volume
                       :start-position start-position :controls controls)
                 (etaf-current-slot 'default)))))

(defun etaf-media--browser-discover (target &optional gallery)
  "Return (ITEMS . INDEX) for TARGET file/directory and optional GALLERY."
  (let* ((expanded (expand-file-name target))
         (files
          (cond
           ((and (listp gallery) gallery)
            (mapcar (lambda (x) (if (stringp x) (expand-file-name x) x)) gallery))
           ((file-directory-p expanded)
            (cl-remove-if-not
             #'etaf-media--supported-file-p
             (sort (directory-files expanded t "\\`[^.]") #'string<)))
           (t
            (let* ((dir (file-name-directory expanded))
                   (siblings (and dir (file-directory-p dir)
                                  (cl-remove-if-not
                                   #'etaf-media--supported-file-p
                                   (sort (directory-files dir t "\\`[^.]") #'string<)))))
              (if (member expanded siblings) siblings (list expanded))))))
         (idx (or (and (not (file-directory-p expanded))
                       (cl-position expanded files :test #'equal))
                  0)))
    (cons files idx)))

(defun etaf-media--browser-probe-item (item &optional on-ready)
  "Return viewer spec plist for gallery ITEM (file path or descriptor plist)."
  (if (and (consp item) (keywordp (car item)))
      item
    (let* ((info (etaf-media--probe-async item nil on-ready))
           (kind (or (plist-get info :kind) 'image))
           (w (plist-get info :width))
           (h (plist-get info :height))
           (dur (plist-get info :duration))
           (attrs (condition-case _err (file-attributes item) (file-error nil)))
           (fsize (and attrs (etaf-media--human-size (file-attribute-size attrs))))
           (folder (file-name-nondirectory
                    (directory-file-name (file-name-directory item))))
           (meta (if (eq kind 'audio)
                     (delq nil (list fsize (unless (string-empty-p folder) folder)))
                   (delq nil
                         (list (when (and (numberp w) (numberp h) (> w 0) (> h 0))
                                 (format "%d×%d" w h))
                               fsize (abbreviate-file-name item))))))
      (list :src item :kind kind :title (file-name-nondirectory item)
            :caption (mapconcat #'identity meta "  ·  ")
            :source-size (when (and (numberp w) (numberp h) (> w 0) (> h 0))
                           (cons w h))
            :duration dur))))

(defun etaf-media--browser-prefetch (raw)
  "Warm async probe and audio metadata/cover caches for upcoming gallery RAW."
  (when (and (not noninteractive) (stringp raw) (file-readable-p raw))
    (etaf-media--probe-async raw nil #'ignore)
    (when (member (etaf-media--source-extension raw) etaf-media-audio-extensions)
      (etaf-media-probe--audio-metadata raw #'ignore))))

(defun etaf-media--open-full-player (src &optional pos)
  "Hand off video SRC at optional POS to `etaf-media-open-video-function'."
  (when (functionp etaf-media-open-video-function)
    (let ((frame (selected-frame)))
      (while (and (frame-live-p frame) (frame-parent frame))
        (setq frame (frame-parent frame)))
      (when (and (frame-live-p frame) (not (eq frame (selected-frame))))
        (if (plist-get (etaf-display-capabilities frame) :graphic)
            (select-frame-set-input-focus frame)
          (select-frame frame))))
    (funcall etaf-media-open-video-function (etaf-media--with-start src pos))))

(defun etaf-media--browser-sync-item
    (items idx total items-ref index-ref current-item-ref mounted-box buffer)
  "Probe gallery item IDX and prefetch next item outside `:render'."
  (let* ((raw (nth idx items))
         (on-ready
          (lambda (_full)
            (when (and (car mounted-box) (buffer-live-p buffer))
              (let* ((now-items (etaf-value items-ref))
                     (now-total (length now-items))
                     (now-idx (max 0 (min (max 0 (1- now-total))
                                          (or (etaf-value index-ref) 0)))))
                (when (equal (nth now-idx now-items) raw)
                  (etaf-set-value current-item-ref
                                  (etaf-media--browser-probe-item raw)))))))
         (item (and raw (etaf-media--browser-probe-item raw on-ready))))
    (unless (equal item (etaf-value current-item-ref))
      (etaf-set-value current-item-ref item))
    (when (> total 1)
      (etaf-media--browser-prefetch (nth (mod (1+ idx) total) items)))))

(etaf-define-component etaf-media--browser-app (&key items-ref index-ref on-close)
  "Standalone gallery shell wrapping `etaf-media--viewer-open'."
  :bindings
  ((buffer (if-let* ((rt (etaf-current-runtime)))
               (etaf-runtime-buffer rt)
             (current-buffer)))
   (mounted-box (list t))
   (current-item-ref (etaf-ref nil :name 'etaf-media-browser-item))
   (host-pal (let ((bg (etaf-media--color-hex (face-background 'default nil t)))
                   (fg (etaf-media--color-hex (face-foreground 'default nil t))))
               (when (and bg fg) (list :ui-bg bg :ui-fg fg))))
   (init-palette (etaf-media--resolve-palette host-pal))
   (viewer-theme (etaf-ref (etaf-media--theme-plist init-palette "#3B82F6")))
   (viewer-appearance (etaf-ref (or (plist-get init-palette :appearance) 'dark))))
  :setup
  (progn
    (etaf-theme-provide viewer-theme)
    (etaf-appearance-provide viewer-appearance)
    (etaf-watch
     (lambda ()
       (let* ((items (etaf-value items-ref))
              (total (length items))
              (idx (max 0 (min (max 0 (1- total)) (or (etaf-value index-ref) 0)))))
         (list items idx total)))
     (lambda (cur _old)
       (etaf-media--browser-sync-item
        (nth 0 cur) (nth 1 cur) (nth 2 cur)
        items-ref index-ref current-item-ref mounted-box buffer))
     :immediate t :flush 'pre :test #'equal)
    (etaf-on-unmounted (lambda () (setcar mounted-box nil))))
  :render
  (let* ((items (etaf-value items-ref))
         (total (length items))
         (idx (max 0 (min (max 0 (1- total)) (or (etaf-value index-ref) 0))))
         (item (etaf-value current-item-ref))
         (can-player (functionp etaf-media-open-video-function)))
    (when item
      (etaf-node
       'etaf-media--viewer-open
       (list :kind (or (plist-get item :kind) 'image)
             :src (plist-get item :src)
             :source-size (plist-get item :source-size)
             :title (plist-get item :title)
             :subtitle (when (> total 1) (format "%d / %d" (1+ idx) total))
             :caption (plist-get item :caption)
             :duration (plist-get item :duration)
             :autoplay t
             :audio (and (plist-get (etaf-display-capabilities) :pixel-stream)
                         (not noninteractive))
             :host-theme host-pal
             :in-portal t
             :on-close on-close
             :on-previous (when (> total 1)
                            (lambda () (etaf-set-value index-ref (mod (1- idx) total))))
             :on-next (when (> total 1)
                        (lambda () (etaf-set-value index-ref (mod (1+ idx) total))))
             :on-open-player (when can-player
                               (lambda (s pos)
                                 (funcall on-close)
                                 (etaf-media--open-full-player s pos))))
       nil))))

;;;###autoload
(defun etaf-media-open (path &optional gallery)
  "Open local media PATH (file or directory) in the universal media browser.
When PATH is a single file, sibling media files form a browsable gallery.
Optional GALLERY overrides sibling discovery with an explicit list."
  (interactive
   (list
    (let ((default (when (and (derived-mode-p 'dired-mode)
                              (fboundp 'dired-get-filename))
                     (dired-get-filename nil t))))
      (if (and default (or (file-directory-p default)
                           (etaf-media--supported-file-p default)))
          default
        (read-file-name "打开媒体文件或目录: " nil default t)))))
  (let* ((discovered (etaf-media--browser-discover path gallery))
         (files (car discovered))
         (start-idx (cdr discovered)))
    (unless files
      (user-error "未找到支持的媒体文件：%s" path))
    (let* ((caller-buf (current-buffer))
           (caller-win (selected-window))
           (caller-pt (point))
           (caller-ws (window-start caller-win))
           (items-ref (etaf-ref files :name 'etaf-media-browser-items))
           (index-ref (etaf-ref start-idx :name 'etaf-media-browser-index))
           (panel-box (list nil))
           (buf-box (list nil))
           (close-fn
            (lambda ()
              (when-let* ((h (car panel-box)))
                (setcar panel-box nil)
                (when-let* ((cf (plist-get h :close)) ((functionp cf)))
                  (funcall cf))
                (etaf-media--restore-window-state
                 caller-buf caller-win caller-pt caller-ws))
              (when-let* ((b (car buf-box)))
                (setcar buf-box nil)
                (when (buffer-live-p b)
                  (when-let* ((rt (etaf-runtime-for-buffer b))
                              ((etaf-runtime-mounted-p rt)))
                    (etaf-unmount rt))
                  (kill-buffer b)))))
           (view-fn (lambda ()
                      (etaf-node 'etaf-media--browser-app
                                 (list :items-ref items-ref :index-ref index-ref
                                       :on-close close-fn)
                                 nil)))
           (host-fn (etaf-media--child-frame-host)))
      (if host-fn
          (let* ((palette (etaf-media--resolve-palette))
                 (theme-ref (etaf-ref (etaf-media--theme-plist palette "#3B82F6")
                                      :name 'etaf-media-browser-theme))
                 (appearance-ref (etaf-ref (or (plist-get palette :appearance) 'dark)
                                           :name 'etaf-media-browser-appearance))
                 (handle (etaf-media--open-in-host
                          host-fn 'etaf-media-browser caller-buf caller-win
                          theme-ref appearance-ref view-fn close-fn)))
            (setcar panel-box handle)
            handle)
        (let ((buf (get-buffer-create "*ETAF Media*")))
          (setcar buf-box buf)
          (etaf-mount buf view-fn)
          (pop-to-buffer-same-window buf)
          buf)))))

(provide 'etaf-media-browser)
;;; etaf-media-browser.el ends here
