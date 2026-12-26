;;; etaf-posframe-chrome.el --- Panel chrome, borders, hover and theme sync -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Buffer preparation, title-bar formatting, content height fitting, border and
;; hover tracking, inactivity visibility reconciliation, and Theme/surface
;; synchronization for `etaf-posframe'.

;;; Code:
(unless (or (featurep 'etaf) (bound-and-true-p etaf--loading)) (require 'etaf nil t))

(require 'cl-lib)
(require 'etaf-reactive)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-posframe-options)
(require 'etaf-posframe-pool)
(require 'posframe nil t)

(declare-function egfx-refresh "egfx" (&optional target))

(defun etaf-posframe--sync-egfx ()
  "Notify mounted `egfx' GPU canvases so floating panels punch real-time holes."
  (when (fboundp 'egfx-refresh)
    (etaf-posframe--safe-call "egfx refresh" #'egfx-refresh)))

;;; Buffer preparation & rendering metrics

(defun etaf-posframe--lines (buffer)
  "Return the number of rendered lines in BUFFER."
  (with-current-buffer buffer
    (save-excursion
      (goto-char (point-min))
      (let ((count 0))
        (while (not (eobp))
          (forward-line 1)
          (cl-incf count))
        count))))

(defconst etaf-posframe--theme-modes
  '((light . "亮") (auto . "随") (dark . "暗"))
  "Segments of the title-bar theme toggle, in display order.
The selected one is the panel's current `:theme'.")

(defun etaf-posframe--format-toggle-strip (options value on-change theme surface)
  "Return OPTIONS as a propertized header-line toggle strip with VALUE selected.
ON-CHANGE is called with the clicked option key.  THEME provides panel and
accent colors; SURFACE is the unselected segment background."
  (let* ((cells (max 3 (apply #'max
                              (mapcar (lambda (option)
                                        (+ 2 (string-width (cdr option))))
                                      options))))
         (border (plist-get theme :ui-panel-border))
         (fg (plist-get theme :ui-panel-fg))
         (accent (plist-get theme :ui-accent))
         (accent-fg (plist-get theme :ui-accent-fg))
         (outline (list :box (list :line-width 1 :color border)))
         pieces)
    (dolist (option options)
      (let* ((key (car option))
             (caption (cdr option))
             (selected (equal key value))
             (padding (- cells (string-width caption)))
             (left (/ padding 2))
             (right (- padding left))
             (map (make-sparse-keymap))
             (text (concat (make-string left ?\s) caption
                           (make-string right ?\s)))
             (press (lambda ()
                      (interactive)
                      (when on-change (funcall on-change key)))))
        (define-key map [header-line mouse-1] press)
        (define-key map [mode-line mouse-1] press)
        (define-key map [mouse-1] press)
        (push (append
               (list text
                     'face (append (list :background (if selected accent
                                                       (or surface
                                                           (plist-get theme :ui-panel-bg)))
                                         :foreground (if selected accent-fg fg)
                                         :weight (if selected 'bold 'normal)
                                         :inverse-video nil)
                                   outline))
               (unless selected
                 (list 'mouse-face
                       (list :background (or (plist-get theme :ui-accent-soft-bg)
                                             (plist-get theme :ui-panel-bg)))))
               (list 'keymap map
                     'help-echo (format "%s" caption)))
              pieces)))
    (apply #'concat
           (mapcar (lambda (piece) (apply #'propertize piece))
                   (nreverse pieces)))))

(defun etaf-posframe--header-format (header theme width &optional modes mode)
  "Return HEADER as a full-width title bar for THEME and WIDTH columns.
MODES, an alist of (MODE . LABEL), adds the theme toggle at the right with
MODE selected; a panel without a switch passes nil and keeps a plain title
bar.  A content may hold a mode its switch does not offer, as the reader's
sepia paper is, and the strip then shows its choices with none selected."
  (when header
    (let* ((text (concat " " header))
           (surface (etaf-posframe--mix (plist-get theme :ui-panel-bg)
                                        (plist-get theme :ui-panel-fg) 0.03))
           (strip (and modes
                       (etaf-posframe--format-toggle-strip
                        modes (and (assq mode modes) mode)
                        #'etaf-posframe--choose-theme-mode theme surface)))
           (padding (max 0 (- width (string-width text)
                              (if strip (string-width strip) 0))))
           (plain (propertize (concat text (make-string padding ?\s))
                              'face (list :background surface
                                          :foreground (plist-get theme :ui-panel-fg)
                                          :weight 'bold
                                          :height 1.0
                                          :inverse-video nil
                                          :box nil
                                          :extend t)
                              'underline (list :color (plist-get theme :ui-panel-border)
                                               :style 'line))))
      (concat plain (or strip "")))))

(defvar-local etaf-posframe--non-scrollable nil
  "Non-nil in panel buffers whose viewport is locked against scrolling.")

(defvar-local etaf-posframe--headerless-drag nil
  "Non-nil in headerless `:draggable t' panel buffers.")

(defvar etaf-posframe--no-scroll-map
  (let ((map (make-sparse-keymap)))
    (dolist (ev '(wheel-up wheel-down double-wheel-up double-wheel-down
                  triple-wheel-up triple-wheel-down mouse-4 mouse-5))
      (define-key map (vector ev) #'ignore))
    (define-key map [remap scroll-up-command] #'ignore)
    (define-key map [remap scroll-down-command] #'ignore)
    (define-key map [remap mwheel-scroll] #'ignore)
    map)
  "Keymap suppressing accidental viewport scrolling in `:scrollable nil' panels.")

(defvar etaf-posframe--just-dragged nil
  "Non-nil for one command cycle after dragging an unfocused headerless panel.")

(defun etaf-posframe--handle-headerless-drag (event)
  "Track drag on a headerless `:draggable t' panel; replay click if not dragged."
  (let* ((start (and (consp event) (event-start event)))
         (win (and start (posn-window start)))
         (frame (and (window-live-p win) (window-frame win)))
         (panel (and frame (etaf-posframe--panel-for-frame frame)))
         (was-focused (and frame (eq (selected-frame) frame))))
    (when (and panel (display-graphic-p) etaf-posframe--drag-fn)
      (let* ((on-move (plist-get (etaf-posframe--panel-options panel) :on-move))
             (moved (progn
                      (raise-frame frame)
                      (funcall etaf-posframe--drag-fn panel on-move))))
        (when (and moved (not was-focused))
          (setq etaf-posframe--just-dragged panel))
        moved))))

(defvar etaf-posframe--headerless-drag-map
  (let ((map (make-sparse-keymap)))
    (define-key map [down-mouse-1]
                (lambda (ev)
                  (interactive "e")
                  (etaf-posframe--handle-headerless-drag ev)))
    map)
  "Keymap enabling smooth body drag on headerless `:draggable t' panels.")

(add-to-list 'emulation-mode-map-alists
             (list (cons 'etaf-posframe--non-scrollable etaf-posframe--no-scroll-map)
                   (cons 'etaf-posframe--headerless-drag etaf-posframe--headerless-drag-map)))

(defun etaf-posframe--lock-scroll (panel &optional window)
  "Keep PANEL's WINDOW pinned to `point-min' when `:scrollable' is nil."
  (when (and panel (not (plist-get (etaf-posframe--panel-options panel) :scrollable)))
    (let* ((buf (etaf-posframe--panel-buffer panel))
           (win (or window (and (buffer-live-p buf) (get-buffer-window buf t)))))
      (when (and (buffer-live-p buf) (window-live-p win))
        (with-current-buffer buf
          (when (> (window-start win) (point-min))
            (set-window-start win (point-min) t)))))))

(defun etaf-posframe--ensure-terminal-borders ()
  "Configure solid box-drawing glyphs for terminal child-frame borders once."
  (when (and (not (display-graphic-p)) (not noninteractive))
    (require 'disp-table)
    (unless standard-display-table
      (setq standard-display-table (make-display-table)))
    (dolist (slot '((box-vertical . ?│) (box-horizontal . ?─)
                    (box-down-right . ?┌) (box-down-left . ?┐)
                    (box-up-right . ?└) (box-up-left . ?┘)))
      (unless (display-table-slot standard-display-table (car slot))
        (set-display-table-slot standard-display-table (car slot)
                                (make-glyph-code (cdr slot)))))))

(defun etaf-posframe--prepare-buffer (buffer header theme width &optional mode scrollable)
  "Set BUFFER up as a panel surface with HEADER and THEME.
MODE adds the title-bar theme toggle over `etaf-posframe--theme-modes', as in
`etaf-posframe--header-format'.  SCROLLABLE defaults to t; nil locks scroll."
  (etaf-posframe--ensure-terminal-borders)
  (let ((theme theme)
        (can-scroll (if (null scrollable) nil t)))
    (with-current-buffer buffer
      (erase-buffer)
      (setq-local truncate-lines t)
      (setq-local buffer-display-table
                  (copy-sequence (or buffer-display-table
                                     standard-display-table
                                     (make-display-table))))
      (set-display-table-slot buffer-display-table 'truncation ?\s)
      (setq-local header-line-format
                  (etaf-posframe--header-format
                   header theme width
                   (and (assq mode etaf-posframe--theme-modes)
                        etaf-posframe--theme-modes)
                   mode))
      (setq-local mode-line-format nil)
      (setq-local tab-line-format nil)
      (setq-local display-line-numbers nil)
      (setq-local frame-title-format "")
      (setq-local left-margin-width nil)
      (setq-local right-margin-width nil)
      (setq-local left-fringe-width nil)
      (setq-local right-fringe-width nil)
      (setq-local fringes-outside-margins 0)
      (setq-local fringe-indicator-alist nil)
      (setq-local show-trailing-whitespace nil)
      (setq-local cursor-type nil)
      (setq-local cursor-in-non-selected-windows nil)
      (setq-local vertical-scroll-bar nil)
      (setq-local horizontal-scroll-bar nil)
      (unless can-scroll
        (setq-local etaf-posframe--non-scrollable t)
        (setq-local scroll-margin 0)
        (setq-local scroll-conservatively 0)
        (setq-local auto-hscroll-mode nil))
      (setq-local track-mouse nil))))

(defun etaf-posframe--frame-args (panel lines)
  "Return the `posframe-show' arguments for PANEL showing LINES of content."
  (let* ((options (etaf-posframe--panel-options panel))
         (placement (etaf-posframe--placement (plist-get options :at)))
         (pwin (etaf-posframe--panel-parent-window panel))
         (pbuf (and (window-live-p pwin) (window-buffer pwin)))
         (position (if (and (etaf-posframe--placement-point-p placement)
                            (buffer-live-p pbuf))
                       (with-current-buffer pbuf
                         (if (> (point-max) (point-min))
                             (max (point-min)
                                  (min (window-point pwin) (1- (point-max))))
                           1))
                     1))
         (title (plist-get options :title))
         (border (plist-get options :border))
         (theme-ref (etaf-posframe--panel-theme panel))
         (theme (and theme-ref (etaf-value theme-ref))))
    (append
     (list :position position
           :width (plist-get options :width)
           :height (+ lines (if title 1 0))
           :min-height (+ 1 (if title 1 0))
           :left-fringe 0
           :right-fringe 0
           :lines-truncate t
           :border-width (if (display-graphic-p)
                             (or (plist-get border :width)
                                 etaf-posframe-border-width)
                           (if (> (or (plist-get border :width)
                                      etaf-posframe-border-width)
                                  0)
                               1
                             0))
           :border-color (or (plist-get border :color)
                             (plist-get theme :ui-panel-border))
           :internal-border-width 0
           :respect-header-line (and title t)
           :accept-focus (and (plist-get options :focusable) t)
           :background-color (or (plist-get theme :ui-panel-bg) "#FFFFFF")
           :foreground-color (or (plist-get theme :ui-fg) "#000000")
           :override-parameters
           (append
            '((horizontal-scroll-bars . nil)
              (vertical-scroll-bars . nil)
              (top-visible . 24)
              (snap-width . 12))
            (when (etaf-posframe--draggable-p options)
              '((drag-with-header-line . t)))
            (when (null (plist-get options :resizable))
              '((drag-internal-border . nil)))))
     (list :poshandler
           (etaf-posframe--placement-poshandler
            (etaf-posframe--placement (plist-get options :at))
            options)))))

;;; Content height fitting & baseline recording

(defun etaf-posframe--fit (panel)
  "Refit PANEL's Runtime to its recorded `:pixel-width' with unconstrained height."
  (let ((runtime (etaf-posframe--panel-runtime panel))
        (width (plist-get (etaf-posframe--panel-options panel) :pixel-width)))
    (etaf-runtime-refit runtime width nil)))

(defun etaf-posframe--text-height (panel window)
  "Return the pixel height of PANEL's rendered content in WINDOW.
A terminal cell is one pixel, and `window-text-pixel-size' counts the header
line there as one of the rows it measures.  Counting the buffer's text rows
keeps the frame at header plus content instead of adding a blank row."
  (let ((buf (etaf-posframe--panel-buffer panel)))
    (when (and (buffer-live-p buf) (window-live-p window))
      (with-current-buffer buf
        (save-excursion
          (goto-char (point-max))
          (skip-chars-backward "\n")
          (unless (etaf-posframe--panel-modal-p panel)
            (while (and (> (point) (point-min))
                        (memq (char-before) '(?\s ?\t ?\n))
                        (not (let ((f (get-text-property (1- (point)) 'face)))
                               (and (listp f) (plist-get f :background)))))
              (backward-char 1)))
          (if (and (display-graphic-p) (eq (window-buffer window) buf))
              (cdr (window-text-pixel-size window nil (point) nil 10000 t))
            (* (count-lines (point-min) (point))
               (frame-char-height (window-frame window)))))))))

(defun etaf-posframe--row-budget (panel)
  "Return PANEL's content row budget, the `:height' it opened with."
  (let ((options (etaf-posframe--panel-options panel)))
    (or (plist-get options :height) etaf-posframe-default-max-height)))

(defun etaf-posframe--resize-to-content (panel window)
  "Fit PANEL's frame height to WINDOW's rendered rows.
Return non-nil when the frame size changed."
  (let* ((frame (window-frame window))
         (options (etaf-posframe--panel-options panel))
         (width (plist-get options :pixel-width))
         (line (frame-char-height frame))
         (header (if (plist-get options :title)
                     (window-header-line-height window)
                   0))
         (limit (+ (* (etaf-posframe--row-budget panel) line) header))
         (content (+ (or (etaf-posframe--text-height panel window) 0) header))
         (height (if (plist-get options :fill-height)
                     limit
                   (min content limit))))
    (when (and width (> height 0)
               (or (/= width (frame-text-width frame))
                   (/= height (frame-text-height frame))))
      (set-frame-size frame width height t)
      t)))

(defun etaf-posframe--fit-height (panel window)
  "Lay PANEL out in its row budget, then fit the frame to the content."
  (let* ((options (etaf-posframe--panel-options panel))
         (width (plist-get options :pixel-width))
         (runtime (etaf-posframe--panel-runtime panel)))
    (etaf-runtime-refit runtime width (etaf-posframe--row-budget panel))
    (etaf-posframe--resize-to-content panel window)
    (etaf-runtime-refit runtime width nil)
    (etaf-posframe--fit panel)
    (etaf-posframe--lock-scroll panel window)))

(defun etaf-posframe--remember-size (panel window)
  "Record WINDOW's settled text size as PANEL's resize baseline."
  (when (window-live-p window)
    (let ((frame (window-frame window)))
      (setf (etaf-posframe--panel-size panel)
            (cons (window-body-width window t) (window-pixel-height window))
            (etaf-posframe--panel-position panel)
            (frame-position frame))
      (etaf-posframe--sync-egfx))))

;;; Borders, hover & visibility

(defun etaf-posframe--border-color (panel focused hovered)
  "Return PANEL's border colour for the FOCUSED or HOVERED state."
  (let* ((theme-ref (etaf-posframe--panel-theme panel))
         (palette (and (etaf-ref-p theme-ref) (etaf-value theme-ref)))
         (options (etaf-posframe--panel-options panel))
         (border (plist-get options :border))
         (surface (or (plist-get palette :ui-panel-bg)
                      (plist-get palette :ui-panel-border)))
         (resting (or (plist-get border :color)
                      (plist-get palette :ui-panel-border)))
         (accent (or (plist-get border :focus)
                     (plist-get palette :ui-accent))))
    (cond ((and focused (plist-get border :focus)) (plist-get border :focus))
          (focused (and surface accent
                        (etaf-posframe--mix surface accent
                                            etaf-posframe-border-focus-strength)))
          (hovered (or (plist-get border :hover)
                       (and surface accent
                            (etaf-posframe--mix surface accent
                                                etaf-posframe-border-hover-strength))))
          (t resting))))

(defun etaf-posframe--paint-border (panel)
  "Colour PANEL's border by whether it holds the focus or the pointer."
  (let ((frame (etaf-posframe--panel-frame panel)))
    (when (frame-live-p frame)
      (let* ((face (if (facep 'child-frame-border)
                       'child-frame-border
                     'internal-border))
             (color (etaf-posframe--border-color
                     panel (eq (selected-frame) frame)
                     (eq panel etaf-posframe--hover-panel))))
        (when (and (stringp color)
                   (color-name-to-rgb color)
                   (not (equal color (face-attribute face :background frame))))
          (set-face-background face color frame))))))

(defun etaf-posframe--paint-borders ()
  "Refresh the focus border of every live panel."
  (dolist (panel etaf-posframe--panels)
    (etaf-posframe--paint-border panel)))

(defun etaf-posframe--panel-should-be-visible-p (panel)
  "Return non-nil when PANEL has no active visibility suppression."
  (and (not (etaf-posframe--panel-inactive-hidden panel))
       (not (etaf-posframe--panel-owner-hidden panel))))

(defun etaf-posframe--pointer-panel ()
  "Return the panel under the mouse pointer, or nil."
  (let* ((position (and (display-graphic-p) (mouse-pixel-position)))
         (frame (car-safe position))
         (x (and (consp (cdr-safe position)) (cadr position)))
         (y (let ((tail (cdr-safe (cdr-safe position))))
              (if (consp tail) (car tail) tail))))
    (when (and (frame-live-p frame)
               (frame-visible-p frame)
               (numberp x) (numberp y)
               (>= x 0) (< x (frame-pixel-width frame))
               (>= y 0) (< y (frame-pixel-height frame)))
      (cl-find-if (lambda (panel)
                    (and (plist-get (etaf-posframe--panel-options panel)
                                    :focusable)
                         (etaf-posframe--panel-should-be-visible-p panel)
                         (eq (etaf-posframe--panel-frame panel) frame)))
                  etaf-posframe--panels))))

(defun etaf-posframe--hover-active-p ()
  "Return non-nil when any graphical visible focusable panel is active."
  (and (display-graphic-p)
       (cl-some (lambda (panel)
                  (let ((frame (etaf-posframe--panel-frame panel)))
                    (and (frame-live-p frame)
                         (frame-visible-p frame)
                         (plist-get (etaf-posframe--panel-options panel)
                                    :focusable)
                         (etaf-posframe--panel-should-be-visible-p panel))))
                etaf-posframe--panels)))

(defun etaf-posframe--refresh-hover ()
  "Point the hover hint at the panel under the pointer.
Return that panel, and paint only when the hint moved."
  (if (not (etaf-posframe--hover-active-p))
      (progn (etaf-posframe--watch-hover) nil)
    (let ((panel (etaf-posframe--pointer-panel)))
      (unless (eq panel etaf-posframe--hover-panel)
        (setq etaf-posframe--hover-panel panel)
        (etaf-posframe--paint-borders))
      panel)))

(defun etaf-posframe--watch-hover ()
  "Keep one pointer timer exactly while a visible focusable panel is on screen."
  (if (etaf-posframe--hover-active-p)
      (unless (timerp etaf-posframe--hover-timer)
        (setq etaf-posframe--hover-timer
              (run-with-timer etaf-posframe--hover-interval
                              etaf-posframe--hover-interval
                              #'etaf-posframe--refresh-hover)))
    (when (timerp etaf-posframe--hover-timer)
      (cancel-timer etaf-posframe--hover-timer)
      (setq etaf-posframe--hover-timer nil))
    (when etaf-posframe--hover-panel
      (setq etaf-posframe--hover-panel nil)
      (etaf-posframe--paint-borders))))

(defun etaf-posframe--focus-pointer-panel ()
  "Give the keyboard to the panel the pointer rests on."
  (when-let* ((panel etaf-posframe--hover-panel)
              (frame (etaf-posframe--panel-frame panel)))
    (when (and (frame-live-p frame)
               (frame-visible-p frame)
               (etaf-posframe--panel-should-be-visible-p panel)
               (not (eq (selected-frame) frame)))
      (etaf-posframe--restore-input-focus frame)
      (setf (etaf-posframe--panel-focused panel) t))))

(defun etaf-posframe--cancel-inactive-timer ()
  "Cancel any pending inactivity hide timer."
  (when (timerp etaf-posframe--inactive-timer)
    (cancel-timer etaf-posframe--inactive-timer)
    (setq etaf-posframe--inactive-timer nil)))

(defun etaf-posframe--apply-panel-visibility (panel)
  "Reconcile PANEL's frame visibility with its suppression flags."
  (let ((frame (etaf-posframe--panel-frame panel)))
    (when (frame-live-p frame)
      (if (etaf-posframe--panel-should-be-visible-p panel)
          (unless (frame-parameter frame 'visibility)
            (when (and (etaf-posframe--panel-modal-p panel)
                       etaf-posframe--recenter-modal-fn)
              (funcall etaf-posframe--recenter-modal-fn panel))
            (make-frame-visible frame)
            (etaf-posframe--sync-egfx)
            (etaf-posframe--watch-hover))
        (when (frame-parameter frame 'visibility)
          (when (eq (selected-frame) frame)
            (let ((parent (etaf-posframe--panel-parent-frame panel)))
              (when (etaf-posframe--frame-active-p parent)
                (select-frame parent))))
          (make-frame-invisible frame t)
          (etaf-posframe--sync-egfx)
          (etaf-posframe--watch-hover))))))

(defun etaf-posframe--emacs-active-p ()
  "Return non-nil when any live non-pooled Emacs frame reports OS focus."
  (cl-some (lambda (frame)
             (and (etaf-posframe--frame-active-p frame)
                  (frame-focus-state frame)))
           (frame-list)))

(defun etaf-posframe--hide-if-inactive ()
  "Hide visible panels when Emacs is still unfocused after debounce."
  (setq etaf-posframe--inactive-timer nil)
  (when (and etaf-posframe-hide-inactive
             (display-graphic-p)
             etaf-posframe--panels
             (not etaf-posframe--dismissing)
             (not etaf-posframe--dragging)
             (not (bound-and-true-p track-mouse))
             (not (etaf-posframe--emacs-active-p)))
    (dolist (panel (copy-sequence etaf-posframe--panels))
      (when (etaf-posframe-live-p panel)
        (setf (etaf-posframe--panel-inactive-hidden panel) t)
        (etaf-posframe--apply-panel-visibility panel)))))

(defun etaf-posframe--sync-activation ()
  "Show or hide the panel frames with Emacs' activation."
  (cond
   ((or (not (and etaf-posframe-hide-inactive (display-graphic-p)))
        (etaf-posframe--emacs-active-p))
    (etaf-posframe--cancel-inactive-timer)
    (dolist (panel (copy-sequence etaf-posframe--panels))
      (when (and (etaf-posframe-live-p panel)
                 (etaf-posframe--panel-inactive-hidden panel))
        (setf (etaf-posframe--panel-inactive-hidden panel) nil)
        (etaf-posframe--apply-panel-visibility panel))))
   ((or etaf-posframe--dismissing
        etaf-posframe--dragging
        (bound-and-true-p track-mouse))
    nil)
   ((not (timerp etaf-posframe--inactive-timer))
    (setq etaf-posframe--inactive-timer
          (run-at-time etaf-posframe--inactive-delay nil
                       #'etaf-posframe--hide-if-inactive)))))

;;; Theme & surface synchronization

(defun etaf-posframe--set-frame-palette (frame palette)
  "Paint FRAME as a panel surface from PALETTE."
  (when (and (frame-live-p frame) (listp palette))
    (let ((bg (plist-get palette :ui-panel-bg))
          (pfg (plist-get palette :ui-panel-fg))
          (fg (plist-get palette :ui-fg)))
      (when (and (stringp bg) (stringp pfg))
        (set-face-attribute 'default frame :background bg :foreground pfg))
      (when (stringp bg)
        (set-frame-parameter frame 'background-color bg))
      (when (stringp fg)
        (set-frame-parameter frame 'foreground-color fg)))))

(defun etaf-posframe--hold-theme (panel)
  "Keep PANEL on the palette it already paints."
  (let* ((theme (etaf-posframe--panel-theme panel))
         (palette (and (etaf-ref-p theme) (etaf-value theme)))
         (frame (etaf-posframe--panel-frame panel)))
    (when (and palette (frame-live-p frame))
      (etaf-posframe--set-frame-palette frame palette)
      (etaf-posframe--paint-border panel))))

(defun etaf-posframe--panel-adopted-p (panel)
  "Return non-nil when PANEL's content declared the surface it paints."
  (let ((surface (etaf-posframe--panel-surface panel)))
    (and surface (etaf-surface-theme surface) t)))

(defun etaf-posframe--panel-modes (panel)
  "Return (MODES MODE) PANEL's title bar offers, or nil when it has no switch."
  (let* ((surface (etaf-posframe--panel-surface panel))
         (modes (and surface (etaf-surface-modes surface)))
         (mode-ref (and surface (etaf-surface-mode surface))))
    (if (and modes mode-ref)
        (list modes (etaf-value mode-ref))
      (let ((option (plist-get (etaf-posframe--panel-options panel) :theme)))
        (when (memq option '(light auto dark))
          (list etaf-posframe--theme-modes option))))))

(defun etaf-posframe--refresh-header (panel palette &optional width)
  "Rebuild PANEL's title bar for PALETTE and the mode it currently shows.
WIDTH, when given, is the new content width of a panel being resized."
  (let ((buffer (etaf-posframe--panel-buffer panel))
        (options (etaf-posframe--panel-options panel))
        (offered (etaf-posframe--panel-modes panel)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (setq-local header-line-format
                    (etaf-posframe--header-format
                     (plist-get options :title) palette
                     (or width (plist-get options :width))
                     (nth 0 offered) (nth 1 offered)))))))

(defun etaf-posframe--update-appearance (panel)
  "Point PANEL's appearance ref at the appearance its content should see."
  (let ((appearance (etaf-posframe--panel-appearance panel))
        (theme (etaf-posframe--panel-theme panel))
        (parent (etaf-posframe--panel-parent-frame panel)))
    (when (etaf-ref-p appearance)
      (let ((value
             (if (etaf-posframe--panel-adopted-p panel)
                 (let ((bg (and (frame-live-p parent)
                                (etaf-posframe--color
                                 (face-attribute 'default :background parent)))))
                   (if (and bg (etaf-posframe--dark-color-p bg)) 'dark 'light))
               (plist-get (and (etaf-ref-p theme) (etaf-value theme)) :ui-mode))))
        (when (and value (not (eq value (etaf-value appearance))))
          (etaf-batch (setf (etaf-value appearance) value)))))))

(defun etaf-posframe--apply-pinned-mode (panel surface)
  "Start SURFACE's content in PANEL's pinned mode, once."
  (when (and surface (not (etaf-posframe--panel-pin-applied panel)))
    (let* ((options (etaf-posframe--panel-options panel))
           (pinned (plist-get options :theme))
           (modes (etaf-surface-modes surface))
           (mode-ref (etaf-surface-mode surface)))
      (when (and mode-ref (memq pinned '(light dark)) (assq pinned modes))
        (setf (etaf-posframe--panel-pin-applied panel) t)
        (unless (eq (etaf-value mode-ref) pinned)
          (etaf-set-value mode-ref pinned))))))

(defun etaf-posframe--sync-surface (panel)
  "Repaint PANEL's chrome from the surface its content declared."
  (let* ((theme-ref (etaf-posframe--panel-theme panel))
         (surface (etaf-posframe--panel-surface panel))
         (source (and surface (etaf-surface-theme surface))))
    (etaf-posframe--apply-pinned-mode panel surface)
    (when (and (etaf-ref-p theme-ref) source)
      (let ((palette (etaf-value source))
            (frame (etaf-posframe--panel-frame panel)))
        (unless (equal palette (etaf-value theme-ref))
          (etaf-batch (setf (etaf-value theme-ref) palette)))
        (when (frame-live-p frame)
          (etaf-posframe--set-frame-palette frame palette)
          (etaf-posframe--paint-border panel))
        (etaf-posframe--update-appearance panel)
        (etaf-posframe--refresh-header panel (etaf-value theme-ref))))))

(defun etaf-posframe--watch-surface (panel)
  "Repaint PANEL's chrome whenever its content's surface changes."
  (let* ((buffer (etaf-posframe--panel-buffer panel))
         (surface (etaf-posframe--panel-surface panel)))
    (when (and surface (buffer-live-p buffer))
      (with-current-buffer buffer
        (let ((scope (etaf-effect-scope :detached t
                                        :name 'etaf-posframe-surface)))
          (setq etaf-posframe--surface-scope scope)
          (etaf-scope-run
           scope
           (lambda ()
             (etaf-watch
              (lambda ()
                (let ((theme (etaf-surface-theme surface))
                      (mode (etaf-surface-mode surface)))
                  (list (and theme (etaf-value theme))
                        (and mode (etaf-value mode)))))
              (lambda (_new _old)
                (when (buffer-live-p buffer)
                  (when-let* ((live (buffer-local-value 'etaf-posframe--panel
                                                        buffer)))
                    (etaf-posframe--sync-surface live))))
              :test #'equal
              :name 'etaf-posframe-surface))))))))

(defun etaf-posframe--apply-theme-to (panel)
  "Derive PANEL's Theme from its parent frame and repaint its title bar."
  (if (etaf-posframe--panel-adopted-p panel)
      (progn
        (etaf-posframe--hold-theme panel)
        (etaf-posframe--update-appearance panel))
    (let ((theme (etaf-posframe--panel-theme panel))
          (parent-frame (etaf-posframe--panel-parent-frame panel))
          (options (etaf-posframe--panel-options panel)))
      (when (and (etaf-ref-p theme) (frame-live-p parent-frame)
                 (memq (plist-get options :theme) '(auto light dark)))
        (let* ((mode (plist-get options :theme))
               (palette (etaf-posframe-theme
                         parent-frame
                         (and (not (eq mode 'auto)) mode)))
               (frame (etaf-posframe--panel-frame panel)))
          (when (frame-live-p frame)
            (etaf-posframe--set-frame-palette frame palette))
          (unless (equal palette (etaf-value theme))
            (etaf-batch (setf (etaf-value theme) palette))
            (etaf-posframe--paint-border panel)
            (etaf-posframe--sync-activation))
          (etaf-posframe--update-appearance panel)
          (etaf-posframe--refresh-header panel palette))))))

(defun etaf-posframe--apply-theme ()
  "Derive every live panel's Theme once from its parent frame."
  (dolist (panel (copy-sequence etaf-posframe--panels))
    (etaf-posframe--apply-theme-to panel)))

(defun etaf-posframe--choose-theme-mode (mode)
  "Switch the current panel to MODE."
  (let ((panel (etaf-posframe--current-panel)))
    (when (etaf-posframe-live-p panel)
      (let* ((surface (etaf-posframe--panel-surface panel))
             (mode-ref (and surface (etaf-surface-mode surface))))
        (cond
         ((and mode-ref (assq mode (etaf-surface-modes surface)))
          (etaf-set-value mode-ref mode))
         ((memq mode '(light auto dark))
          (setf (etaf-posframe--panel-options panel)
                (plist-put (copy-sequence (etaf-posframe--panel-options panel))
                           :theme mode))
          (etaf-posframe--apply-theme-to panel)))))))

(defun etaf-posframe--theme-changed (&rest _)
  "Coalesce a theme switch into one pass after the current command."
  (dolist (panel etaf-posframe--panels)
    (etaf-posframe--hold-theme panel))
  (when (timerp etaf-posframe--theme-timer)
    (cancel-timer etaf-posframe--theme-timer))
  (setq etaf-posframe--theme-timer
        (and etaf-posframe--panels
             (run-at-time 0 nil #'etaf-posframe--apply-theme))))

(provide 'etaf-posframe-chrome)
;;; etaf-posframe-chrome.el ends here
