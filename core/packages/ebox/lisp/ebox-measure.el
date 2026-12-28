;;; ebox-measure.el --- Pixel measurement and pass context for Ebox -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Owns `ebox--layout-ctx' for threading layout/paint pass state without deep
;; dynamic variable stacks, delegates raw pixel measurement and Unicode
;; clustering to `ebox-text-metrics', caches per-face glyph advances, builds
;; interned pixel spaces and display twins, and computes row strut heights.

;;; Code:

(require 'cl-lib)
(require 'ebox-text-metrics)

;; The graphical branch is not entered on builds without native fonts.
(declare-function font-info "font.c" (name &optional frame))

;;;; Pass execution context

(cl-defstruct (ebox--layout-ctx (:constructor ebox--layout-ctx-make)
                                (:copier nil))
  "Explicit execution context for one style, layout, or paint pass."
  vw vh current-mount image-background measure-buffer measure-frame
  measure-override measure-tag active-metric-key active-metrics
  (active-row-strut 'unset)
  damage record)

(defvar ebox--ctx nil
  "Active `ebox--layout-ctx' for the current style, layout, or paint pass.")

(defsubst ebox--ctx-vw ()
  "Return active pass viewport width in pixels, or nil."
  (and ebox--ctx (ebox--layout-ctx-vw ebox--ctx)))

(defsubst ebox--ctx-vh ()
  "Return active pass viewport height in lines, or nil."
  (and ebox--ctx (ebox--layout-ctx-vh ebox--ctx)))

(defsubst ebox--ctx-mount ()
  "Return active pass mount, or nil."
  (and ebox--ctx (ebox--layout-ctx-current-mount ebox--ctx)))

(defsubst ebox--ctx-measure-buffer ()
  "Return active pass measuring buffer, or nil."
  (and ebox--ctx (ebox--layout-ctx-measure-buffer ebox--ctx)))

(defsubst ebox--ctx-measure-frame ()
  "Return active pass explicit measuring frame, or nil."
  (and ebox--ctx (ebox--layout-ctx-measure-frame ebox--ctx)))

(defsubst ebox--ctx-measure-override ()
  "Return active paint-target measure override callback, or nil."
  (and ebox--ctx (ebox--layout-ctx-measure-override ebox--ctx)))

(defsubst ebox--ctx-measure-tag ()
  "Return active paint-target metric isolation tag, or nil."
  (and ebox--ctx (ebox--layout-ctx-measure-tag ebox--ctx)))

(defsubst ebox--ctx-active-metric-key ()
  "Return active pass metric context key, or nil."
  (and ebox--ctx (ebox--layout-ctx-active-metric-key ebox--ctx)))

(defsubst ebox--ctx-active-metrics ()
  "Return active pass display metrics plist, or nil."
  (and ebox--ctx (ebox--layout-ctx-active-metrics ebox--ctx)))

(defsubst ebox--ctx-active-row-strut ()
  "Return active pass precomputed row strut, or `unset'."
  (if ebox--ctx (ebox--layout-ctx-active-row-strut ebox--ctx) 'unset))

(defsubst ebox--ctx-image-background ()
  "Return active pass image compositing background, or nil."
  (and ebox--ctx (ebox--layout-ctx-image-background ebox--ctx)))

(defsubst ebox--ctx-record-p ()
  "Return non-nil when the active layout pass records damage."
  (and ebox--ctx (ebox--layout-ctx-record ebox--ctx)))

(defsubst ebox--ctx-damage ()
  "Return damage list accumulated in the active layout pass."
  (and ebox--ctx (ebox--layout-ctx-damage ebox--ctx)))

(defsubst ebox--ctx-set-damage (damages)
  "Store DAMAGES on the active layout context."
  (when ebox--ctx
    (setf (ebox--layout-ctx-damage ebox--ctx) damages)))

(defsubst ebox--ctx-push-damage (entry)
  "Push damage ENTRY onto the active layout context."
  (when ebox--ctx
    (push entry (ebox--layout-ctx-damage ebox--ctx))))

;;;; Metric caches and extension hooks

(defconst ebox--face-table-max-entries 512
  "Maximum cached metric-face tables per context before eviction.")

(defconst ebox--face-alias-max-entries 1024
  "Maximum cached raw-face aliases per context before eviction.")

(defconst ebox--cluster-width-cache-max-entries 4096
  "Maximum cached multi-character cluster widths before eviction.")

(defconst ebox--space-cache-max-entries 4096
  "Maximum cached pixel spaces before eviction.")

(defvar ebox--width-tables (make-hash-table :test 'eq :weakness 'key)
  "Weak map from buffer metric contexts to per-tag cache entries.")

(defun ebox--width-table-entry (base tag)
  "Return `(KEY METRIC-TABLES . ALIAS-TABLES)' for metric BASE and TAG."
  (let* ((by-tag (or (gethash base ebox--width-tables)
                     (puthash base (make-hash-table :test 'equal)
                              ebox--width-tables)))
         (entry (gethash tag by-tag)))
    (or entry
        (puthash tag
                 (cons (cons base tag)
                       (cons (make-hash-table :test 'equal)
                             (make-hash-table :test 'equal)))
                 by-tag))))

(defvar ebox--cluster-width-cache (make-hash-table :test 'equal)
  "Bounded width cache for multi-character clusters keyed by metric and text.")

(defvar ebox--width-epoch 0
  "Counter incremented whenever measurement caches are cleared.")

(defvar-local ebox--metric-snapshot nil
  "Immutable snapshot of the values `ebox--metric-key' depends on.")

(defvar-local ebox--metric-context nil
  "Cached metric context key of this buffer.")

(defvar ebox--fit-candidate-fn nil
  "Hook `(CHAR) -> BOOL' registered by `ebox-emoji'.")

(defvar ebox--fit-candidate-string-fn nil
  "Hook `(STRING) -> BOOL' registered by `ebox-emoji'.")

(defvar ebox--fitted-width-fn nil
  "Hook `(CLUSTER FACE) -> PIXELS' registered by `ebox-emoji'.")

(defvar ebox--cache-clear-hooks nil
  "Zero-argument hooks run by `ebox-clear-cache'.")

(defvar ebox--refresh-all-mounts-fn nil
  "Zero-argument hook registered by `ebox-viewport' to refresh live mounts.")

(defun ebox--metric-key ()
  "Return the active metric context key, or compute this buffer's key.
A layout binds one key for all its faces; the inputs cannot change until
the pass finishes."
  (or (ebox--ctx-active-metric-key) (ebox--compute-metric-key)))

(defun ebox--measuring-window ()
  "Return the window whose frame decides display metrics.
Use an explicitly bound measuring frame, then a window showing the current
buffer, then the selected window."
  (let ((frame (ebox--ctx-measure-frame)))
    (if frame
        (frame-selected-window frame)
      (or (get-buffer-window (current-buffer) t) (selected-window)))))

(defun ebox--text-display-p ()
  "Return non-nil when layout targets character cells, not graphical pixels.
Read the frame of the window the current buffer is displayed in, or the
selected window when it is hidden.  Terminals cannot render font metrics
such as a larger font size, so callers substitute an attribute they support."
  (null (window-system (window-frame (ebox--measuring-window)))))

(defconst ebox--metric-neutral-attributes
  '(:foreground :background :distant-foreground :underline
    :strike-through :extend :stipple)
  "Face attributes that never change glyph advances or line metrics.")

(defun ebox--metric-face (face)
  "Return the face whose metrics FACE shares.
A plist naming only metric-neutral attributes measures like the default
face, and a list of faces drops such members.  `:overline' stays: it adds
`overline-margin' pixels to a row's ascent."
  (cond ((atom face) face)
        ((keywordp (car face))
         (let ((rest face))
           (while (and rest (memq (car rest) ebox--metric-neutral-attributes))
             (setq rest (cddr rest)))
           (and rest face)))
        (t (let ((kept (delq nil (mapcar #'ebox--metric-face face))))
             (if (cdr kept) kept (car kept))))))

(defun ebox--merge-face (own face)
  "Return the face list painting text face OWN over node FACE."
  (cond ((null face) own)
        ((and (consp own) (not (keywordp (car own)))) (append own (list face)))
        (t (list own face))))

(defun ebox--normalize-remap-metrics (remapping)
  "Return metric-significant entries of face REMAPPING."
  (delq nil
        (mapcar (lambda (entry)
                  (let ((metric (ebox--metric-face (cdr entry))))
                    (unless (equal metric (car entry))
                      (cons (car entry) metric))))
                (copy-tree remapping))))

(defun ebox--effective-metric-frame (raw-frame ws font height)
  "Return parent frame when child RAW-FRAME shares WS, FONT, and HEIGHT."
  (let ((parent (and ws (frame-parent raw-frame))))
    (if (and parent
             (frame-live-p parent)
             (eq (window-system parent) ws)
             (equal (frame-parameter parent 'font) font)
             (equal (face-attribute 'default :height parent) height))
        parent
      raw-frame)))

(defun ebox--compute-metric-key ()
  "Return an immutable key for the measuring buffer's metric context.
Covers frame, font, default face height, measurement epoch, face remapping,
and canonical display locals from `ebox--tm-buffer-locals'."
  (with-current-buffer (or (ebox--ctx-measure-buffer) (current-buffer))
    (let* ((raw-frame (window-frame (ebox--measuring-window)))
           (ws (window-system raw-frame))
           (font (and ws (frame-parameter raw-frame 'font)))
           (height (and ws (face-attribute 'default :height raw-frame)))
           (frame (ebox--effective-metric-frame raw-frame ws font height))
           (locals (mapcar (lambda (var)
                             (and (boundp var) (symbol-value var)))
                           (ebox--tm-buffer-locals)))
           (now (list ebox--width-epoch frame font height locals)))
      (unless (equal now ebox--metric-snapshot)
        (setq ebox--metric-snapshot (copy-tree now)
              ebox--metric-context
              (list ebox--width-epoch frame font height
                    overline-margin line-spacing
                    (copy-tree default-text-properties)
                    (copy-tree char-property-alias-alist)
                    (and (boundp 'buffer-display-table) buffer-display-table)
                    tab-width
                    (ebox--normalize-remap-metrics face-remapping-alist))))
      (car (ebox--width-table-entry ebox--metric-context
                                    (ebox--ctx-measure-tag))))))

(defvar-local ebox--display-metrics-cache nil
  "Last font context and effective default-face metrics for this buffer.")

(defconst ebox--line-probes "0汉"
  "Characters whose fonts set a row's height: Latin and CJK body text.
A font that reaches further than the Latin one for text the reader reads as
prose raises the line.  Fonts for decoration and rarer scripts stay out;
their glyphs are fitted into the line instead.")

(defun ebox--line-box (face frame)
  "Return (HEIGHT . ASCENT) of the tallest of `ebox--line-probes' under FACE.
A row takes the largest ascent plus the largest descent of the glyphs in it,
so body text in a taller font sizes the line rather than shrinking its glyphs
into a line set by another script."
  (with-temp-buffer
    (let ((height 0) (ascent 0) (descent 0))
      (dolist (char (string-to-list ebox--line-probes))
        (when-let* ((font (font-at 0 nil
                                   (propertize (char-to-string char)
                                               'face face)))
                    (info (font-info font frame)))
          (setq height (max height (aref info 3))
                ascent (max ascent (aref info 8))
                descent (max descent (aref info 9)))))
      (cons (max 1 height (+ ascent descent)) ascent))))

(defun ebox--compute-graphical-metrics (buffer window frame)
  "Compute graphical display metrics plist for BUFFER on WINDOW's FRAME."
  (let ((face (or (cdr (assq 'default face-remapping-alist)) 'default)))
    (with-selected-window window
      (let* ((box (ebox--line-box face frame))
             (height (car box))
             (ascent (cdr box)))
        (list :char-width (max 1 (ebox--tm-string-pixel-width "0" buffer))
              :line-height height
              :ascent (min 100 (max 1 (ceiling (* 100.0 ascent) height))))))))

(defun ebox--display-metrics (&optional buffer-or-name)
  "Read BUFFER-OR-NAME's cached metrics without allocating on a cache hit.
The returned plist belongs to the measuring layer and must not be changed."
  (with-current-buffer (or buffer-or-name (current-buffer))
    (let* ((buf (current-buffer))
           (ebox--ctx (ebox--layout-ctx-make
                       :measure-buffer buf
                       :measure-frame (ebox--ctx-measure-frame)
                       :measure-override (ebox--ctx-measure-override)
                       :measure-tag (ebox--ctx-measure-tag)))
           (window (ebox--measuring-window))
           (frame (window-frame window))
           (context (ebox--metric-key))
           (cache (car ebox--display-metrics-cache)))
      (unless (equal context cache)
        (setq ebox--display-metrics-cache
              (cons context
                    (if (not (window-system frame))
                        '(:char-width 1 :line-height 1 :ascent 100)
                      (ebox--compute-graphical-metrics buf window frame)))))
      (cdr ebox--display-metrics-cache))))

(defun ebox-display-metrics (&optional buffer-or-name)
  "Return BUFFER-OR-NAME's effective default-face metrics as a fresh plist.
Default to the current buffer.  :char-width and :line-height are positive
pixel sizes; :ascent is the image ascent percentage matching the baseline.
Honor buffer-local text scaling on its displaying frame, or the selected
frame when hidden.  Text displays return unit cells and 100 percent ascent.
An unknown buffer signals `error'."
  (copy-sequence (ebox--display-metrics buffer-or-name)))

(defun ebox--frame-metrics (frame)
  "Return (CELL-WIDTH LINE-HEIGHT ASCENT-PERCENT) for graphical FRAME, or nil.
Reads the active measuring buffer's effective default face on FRAME."
  (when (display-graphic-p frame)
    (let* ((target (or frame (selected-frame)))
           (active-frame
            (when (ebox--ctx-active-metrics)
              (or (ebox--ctx-measure-frame)
                  (let ((buf (or (ebox--ctx-measure-buffer) (current-buffer))))
                    (window-frame (or (get-buffer-window buf t)
                                      (selected-window)))))))
           (active (and (eq target active-frame)
                        (ebox--ctx-active-metrics)))
           (metrics
            (or active
                (let ((ebox--ctx (ebox--layout-ctx-make
                                  :measure-buffer (ebox--ctx-measure-buffer)
                                  :measure-frame target
                                  :measure-override (ebox--ctx-measure-override)
                                  :measure-tag (ebox--ctx-measure-tag))))
                  (ebox--display-metrics (ebox--ctx-measure-buffer))))))
      (list (plist-get metrics :char-width)
            (plist-get metrics :line-height)
            (plist-get metrics :ascent)))))

;;;; Face tables and raw measurement

(defvar ebox--face-memo (make-vector 3 nil)
  "The last [CONTEXT-KEY FACE TABLE] lookup of `ebox--face-table'.")

(defun ebox--face-table (face)
  "Return the metric table of FACE for the current measuring context.
Faces with equal metric attributes share one table: painting conses fresh
face plists, which must not re-measure every character."
  (let ((key (ebox--metric-key))
        (memo ebox--face-memo))
    (if (and (aref memo 2) (eq face (aref memo 1)) (eq key (aref memo 0)))
        (aref memo 2)
      (let* ((pair (cdr (ebox--width-table-entry (car key) (cdr key))))
             (metrics (car pair))
             (aliases (cdr pair))
             (table
              (or (gethash face aliases)
                  (let* ((metric (ebox--metric-face face))
                         (shared
                          (or (gethash metric metrics)
                              (progn
                                (when (>= (hash-table-count metrics)
                                          ebox--face-table-max-entries)
                                  (clrhash metrics)
                                  (clrhash aliases))
                                (puthash metric
                                         (cons (make-vector 128 nil)
                                               (make-hash-table :test 'eq))
                                         metrics)))))
                    (when (>= (hash-table-count aliases)
                              ebox--face-alias-max-entries)
                      (clrhash aliases))
                    (puthash face shared aliases)
                    shared))))
        (aset memo 0 key)
        (aset memo 1 face)
        (aset memo 2 table)
        table))))

(defvar ebox--settled-windows (make-hash-table :test 'eq :weakness 'key)
  "Windows already checked by `ebox--settle-measuring-frame'.")

(defun ebox--settle-measuring-frame ()
  "Redisplay once before measuring on a window redisplay has not seen.
Each window is checked once, so iconified or hidden frames do not cost a
redisplay per flush."
  (let ((window (selected-window)))
    (when (and (not noninteractive)
               (display-graphic-p)
               (not (gethash window ebox--settled-windows)))
      (puthash window t ebox--settled-windows)
      (when (zerop (window-old-pixel-width window))
        (redisplay t)))))

(defun ebox--measure-raw (string)
  "Measure STRING with active paint-target override or `ebox-text-metrics'."
  (let ((override (ebox--ctx-measure-override)))
    (if (and (functionp override)
             (or (zerop (length string))
                 (null (get-text-property 0 'display string))))
        (max 0 (round (or (funcall override
                                   string
                                   (and (> (length string) 0)
                                        (get-text-property 0 'face string)))
                          0)))
      (ebox--tm-string-pixel-width
       string (or (ebox--ctx-measure-buffer) (current-buffer))))))

(defun ebox--measure-raw-size (string)
  "Return STRING's (WIDTH . HEIGHT) in pixels in the measuring context."
  (ebox--tm-string-pixel-size
   string (or (ebox--ctx-measure-buffer) (current-buffer))))

(defun ebox--char-width (char face)
  "Return the pixel width of CHAR displayed with FACE."
  (let ((table (ebox--face-table face)))
    (if (< char 128)
        (let ((vector (car table)))
          (or (aref vector char)
              (aset vector char
                    (ebox--measure-raw
                     (if face (propertize (string char) 'face face)
                       (string char))))))
      (let ((hash (cdr table)))
        (or (gethash char hash)
            (puthash char
                     (if (and (null (ebox--ctx-measure-override))
                              ebox--fit-candidate-fn
                              (funcall ebox--fit-candidate-fn char))
                         (funcall ebox--fitted-width-fn (string char) face)
                       (ebox--measure-raw
                        (if face (propertize (string char) 'face face)
                          (string char))))
                     hash))))))

(defconst ebox--width-probe (concat (number-sequence 32 126) "汉")
  "Characters whose widths identify a face's horizontal metrics.")

(defun ebox--face-widths (face)
  "Return the widths of `ebox--width-probe' under FACE, measured once."
  (let ((table (cdr (ebox--face-table face))))
    (or (gethash 'probe table)
        (puthash 'probe (mapcar (lambda (char) (ebox--char-width char face))
                                ebox--width-probe)
                 table))))

(defun ebox--same-widths-p (a b)
  "Return non-nil when faces A and B give the probe characters equal widths.
A monospaced font keeps its advance across weights, so a weight change
under it repaints without moving text."
  (or (eq a b) (equal (ebox--face-widths a) (ebox--face-widths b))))

;;;; Line heights and row strut

(defvar ebox--default-height-cache nil
  "Cons of a metric key and the default face height in 1/10 pt.")

(defun ebox--remapped-default-height (base remapping)
  "Apply buffer-local `default' face REMAPPING heights on top of BASE."
  (let ((height base)
        (specs (cdr (assq 'default remapping))))
    (when (and (consp specs) (keywordp (car specs)))
      (setq specs (list specs)))
    (dolist (spec (reverse (if (listp specs) specs (list specs))))
      (cond
       ((and (consp spec) (keywordp (car spec)))
        (let ((h (plist-get spec :height)))
          (cond ((integerp h) (setq height h))
                ((floatp h) (setq height (round (* height h)))))))
       ((and (symbolp spec) (not (eq spec 'default)) (facep spec))
        (let ((h (face-attribute spec :height nil t)))
          (cond ((integerp h) (setq height h))
                ((floatp h) (setq height (round (* height h)))))))))
    (max 10 height)))

(defun ebox--default-height ()
  "Return the default face's height in 1/10 pt on the measuring frame.
Every size in Ebox is expressed against this number, so a reader who
changes the default font scales the whole interface with it."
  (let ((context (ebox--metric-key)))
    (if (equal context (car ebox--default-height-cache))
        (cdr ebox--default-height-cache)
      (let* ((buf (or (ebox--ctx-measure-buffer) (current-buffer)))
             (window (with-current-buffer buf (ebox--measuring-window)))
             (frame (window-frame window))
             (height (if (window-system frame)
                         (with-selected-window window
                           (face-attribute 'default :height frame))
                       120)))
        (when (floatp height)
          (setq height (round (* 100 height))))
        (setq height (if (and (integerp height) (>= height 10)) height 120))
        (setq height (ebox--remapped-default-height
                      height (buffer-local-value 'face-remapping-alist buf)))
        (setq ebox--default-height-cache (cons context height))
        height))))

(defun ebox--font-height (ratio)
  "Return the absolute face height in 1/10 pt for RATIO of the body size.
A style declares a ratio, so 1.42 means one and a half times the reader's
body text, whatever its point size and the screen resolution."
  (max 10 (round (* (ebox--default-height) (float ratio)))))

(defun ebox--face-size (face)
  "Return FACE's height in 1/10 pt, composing FACE the way Emacs does.
A float `:height' scales the height accumulated before it, an integer sets
it, and a face that names neither keeps the default height."
  (let ((height (ebox--default-height))
        (items (if (and (consp face) (not (keywordp (car face)))) face (list face))))
    (dolist (item items)
      (when (and (consp item) (keywordp (car item)))
        (let ((own (plist-get item :height)))
          (cond ((integerp own) (setq height own))
                ((floatp own) (setq height (round (* height own))))))))
    (max 10 height)))

(defun ebox--face-text-height (face)
  "Return the pixel height of ordinary Latin text under FACE.
This is the shortest a row of FACE's text can be, so the row strut uses it
to decide whether a row needs holding at the line height."
  (let ((hash (cdr (ebox--face-table face))))
    (or (gethash 'text-height hash)
        (puthash 'text-height
                 (cdr (ebox--measure-raw-size
                       (if face (propertize "0" 'face face) "0")))
                 hash))))

(defun ebox--face-body-height (face)
  "Return the pixel height of FACE's body text, Latin and CJK.
The probe covers the same scripts the default face's line box uses.  A face
that makes text larger therefore keeps its Chinese as tall as its Latin
instead of reading the CJK font as an overflowing fallback glyph."
  (let ((hash (cdr (ebox--face-table face))))
    (or (gethash 'body-height hash)
        (puthash 'body-height
                 (cdr (ebox--measure-raw-size
                       (if face
                           (propertize ebox--line-probes 'face face)
                         ebox--line-probes)))
                 hash))))

(defun ebox--face-line-height (face)
  "Return the pixel height of a line of ordinary text under FACE."
  (let ((hash (cdr (ebox--face-table face))))
    (or (gethash 'line-height hash)
        (puthash 'line-height
                 (max (plist-get
                       (or (ebox--ctx-active-metrics)
                           (ebox--display-metrics (ebox--ctx-measure-buffer)))
                       :line-height)
                      (ebox--face-body-height face))
                 hash))))

(defvar ebox--row-strut-cache nil
  "Cons of a row-metric key and the row strut built from it.")

(defun ebox--row-strut ()
  "Return the shared string that fills a published row to one line height.
Its zero-width space is exactly the line high and places the baseline where
images align, so a row holding only shorter glyphs still measures one line.
It starts the row, inside the visible area, so the truncation boundary
cannot drop it.  Return nil when ordinary text already reaches the line."
  (let ((active (ebox--ctx-active-row-strut)))
    (if (not (eq active 'unset))
        active
      (let* ((metrics (or (ebox--ctx-active-metrics)
                          (ebox--display-metrics (ebox--ctx-measure-buffer))))
             (line (plist-get metrics :line-height))
             (ascent (plist-get metrics :ascent))
             (text (ebox--face-text-height nil))
             (key (list line ascent text ebox--width-epoch)))
        (unless (equal key (car ebox--row-strut-cache))
          (setq ebox--row-strut-cache
                (cons key (and (> line text)
                               (propertize "\u200b"
                                           'display (list 'space :width '(0)
                                                          :height (list line)
                                                          :ascent ascent))))))
        (cdr ebox--row-strut-cache)))))

;;;; Units, segments, and display widths

(defun ebox--plain-string-p (string)
  "Return non-nil when STRING carries no text properties."
  (and (null (text-properties-at 0 string))
       (null (next-property-change 0 string))))

(defun ebox--display-free-p (string)
  "Return non-nil when no part of STRING carries a `display' property."
  (and (null (get-text-property 0 'display string))
       (null (next-single-property-change 0 'display string))))

(defun ebox--fixed-space-width (display)
  "Return the fixed pixel width of DISPLAY space spec, or nil."
  (when (and (eq (car-safe display) 'space)
             (not (plist-member (cdr display) :align-to)))
    (let ((width (plist-get (cdr display) :width)))
      (and (consp width) (numberp (car width)) (null (cdr width))
           (car width)))))

(defvar ebox--image-widths (make-hash-table :test 'eq :weakness 'key)
  "Map of image display specification to (REMAP-KEY . WIDTH).")

(defun ebox--slice-width (display start end)
  "Return the pixel width of one glyph START..END showing image slice DISPLAY.
Return nil unless DISPLAY contains a slice with pixel W and an image.
Other display modifiers, such as `raise', do not change the slice width."
  (and (= end (1+ start)) (consp (car-safe display))
       (let ((slice (if (eq (car-safe (car display)) 'slice) (car display)
                      (assq 'slice display))))
         (and slice (natnump (nth 3 slice))
              (or (eq (car-safe (cadr display)) 'image) (assq 'image display))
              (nth 3 slice)))))

(defun ebox--segment-width (string start end face)
  "Measure STRING from START to END under FACE, honoring its properties."
  (let ((segment (substring string start end)))
    (when face
      (add-face-text-property 0 (length segment) face t segment))
    (ebox--measure-raw segment)))

(defun ebox--display-width (string start end &optional face)
  "Measure display run START..END of STRING under FACE.
Fixed spaces need no measurement, Kitty placeholder cells occupy one text
column each, and an image keeps its width while its specification object
and the measuring context stay the same."
  (let ((display (get-text-property start 'display string)))
    (or (and (get-text-property start 'ebox-kitty-image string)
             (- end start))
        (ebox--fixed-space-width display)
        (ebox--slice-width display start end)
        (if (eq (car-safe display) 'image)
            (let ((key (ebox--metric-key))
                  (cached (gethash display ebox--image-widths)))
              (if (and cached (eq (car cached) key))
                  (cdr cached)
                (cdr (puthash display
                              (cons key (ebox--measure-raw
                                         (substring string start end)))
                              ebox--image-widths))))
          (ebox--segment-width string start end face)))))

(defun ebox--cluster-width (string start next face)
  "Return the width of cluster START..NEXT in plain STRING under FACE."
  (if (= next (1+ start))
      (ebox--char-width (aref string start) face)
    (let* ((text (substring-no-properties string start next))
           (metric (ebox--metric-face face))
           (key (list (ebox--metric-key) metric text)))
      (or (gethash key ebox--cluster-width-cache)
          (progn
            (when (>= (hash-table-count ebox--cluster-width-cache)
                      ebox--cluster-width-cache-max-entries)
              (clrhash ebox--cluster-width-cache))
            (puthash key (if (and (null (ebox--ctx-measure-override))
                                  ebox--fit-candidate-string-fn
                                  (funcall ebox--fit-candidate-string-fn text))
                             (funcall ebox--fitted-width-fn text face)
                           (ebox--measure-raw
                            (if face (propertize text 'face face) text)))
                     ebox--cluster-width-cache))))))

(defun ebox--units (string face)
  "Return STRING's display units as a list of (START END WIDTH).
Plain grapheme clusters, runs sharing one replacing display property, and
fixed display spaces are one unit each.  FACE is the node's font face."
  (let ((pos 0) (len (length string)) units)
    (if (ebox--plain-string-p string)
        (while (< pos len)
          (let ((next (ebox--tm-cluster-end string pos len)))
            (push (list pos next (ebox--cluster-width string pos next face))
                  units)
            (setq pos next)))
      (while (< pos len)
        (let* ((display (get-text-property pos 'display string))
               (space (and display (ebox--fixed-space-width display)))
               (next (if display
                         (or (next-single-property-change pos 'display string len)
                             len)
                       (ebox--tm-cluster-end string pos len)))
               (width
                (cond (space space)
                      (display (ebox--display-width string pos next face))
                      ((get-text-property pos 'face string)
                       (ebox--cluster-width
                        string pos next
                        (ebox--merge-face (get-text-property pos 'face string)
                                          face)))
                      (t (ebox--cluster-width string pos next face)))))
          (push (list pos next width) units)
          (setq pos next))))
    (nreverse units)))

(defun ebox--text-width (string face)
  "Return the display width of one-line STRING under FACE."
  (if (ebox--plain-string-p string)
      (let ((pos 0) (len (length string)) (total 0))
        (while (< pos len)
          (let ((char (aref string pos)))
            (if (and (< char 128)
                     (let ((next (1+ pos)))
                       (or (>= next len) (< (aref string next) 128))))
                (setq total (+ total (ebox--char-width char face))
                      pos (1+ pos))
              (let ((next (ebox--tm-cluster-end string pos len)))
                (setq total (+ total (ebox--cluster-width string pos next face))
                      pos next)))))
        total)
    (let ((total 0))
      (dolist (unit (ebox--units string face) total)
        (setq total (+ total (nth 2 unit)))))))

(defun ebox--line-width (line)
  "Return the display width of composed LINE, honoring its own faces."
  (let ((pos 0) (len (length line)) (total 0))
    (while (< pos len)
      (let* ((display (get-text-property pos 'display line))
             (space (and display (ebox--fixed-space-width display)))
             (next (if display
                       (or (next-single-property-change pos 'display line len) len)
                     (min (or (next-single-property-change pos 'face line len) len)
                          (or (next-single-property-change pos 'display line len)
                              len)))))
        (setq total
              (+ total
                 (cond (space space)
                       (display (ebox--display-width line pos next))
                       (t (ebox--text-width
                           (substring-no-properties line pos next)
                           (get-text-property pos 'face line))))))
        (setq pos next)))
    total))

;;;; Spaces, property comparison, and display twins

(defvar ebox--space-cache (make-hash-table :test 'equal)
  "Interned pixel spaces keyed by (WIDTH . FACE).")

(defun ebox--space (width &optional face)
  "Return a one-character space WIDTH pixels wide painted with FACE.
Return the empty string when WIDTH is not positive."
  (if (<= width 0)
      ""
    (let ((key (cons width face)))
      (or (gethash key ebox--space-cache)
          (progn
            (when (>= (hash-table-count ebox--space-cache)
                      ebox--space-cache-max-entries)
              (clrhash ebox--space-cache))
            (puthash key
                     (let* ((display (list 'space :width (list width)))
                            (string (propertize " " 'display display)))
                       (when face (put-text-property 0 1 'face face string))
                       string)
                     ebox--space-cache))))))

(defun ebox--props-same-p (a b)
  "Return non-nil when text property lists A and B paint alike.
Painting conses fresh faces, which compare by value.  Display values compare
by identity, since Emacs joins adjacent characters with `eq' displays and the
buffer must keep exactly the composed line's objects; other values, such as
node records, compare by identity because `equal' would descend into the
tree they link to."
  (while (and a b (eq (car a) (car b))
              (let ((x (cadr a)) (y (cadr b)))
                (or (eq x y)
                    (and (eq (car a) 'face) (equal x y)))))
    (setq a (cddr a) b (cddr b)))
  (and (null a) (null b)))

(defvar ebox--display-twins (make-hash-table :test 'eq :weakness 'key)
  "An equal but distinct copy of each shared display value, in both directions.")

(defun ebox--display-twin (display)
  "Return an equal copy of DISPLAY that never compares `eq' to it."
  (or (gethash display ebox--display-twins)
      (let ((twin (copy-sequence display)))
        (puthash twin display ebox--display-twins)
        (puthash display twin ebox--display-twins)
        twin)))

(defvar ebox--twin-strings (make-hash-table :test 'eq :weakness 'key)
  "One-character strings whose first character shows an alternate display.")

(defun ebox--twin-first (part display)
  "Return PART with its first character showing DISPLAY's alternate.
PART starts with the shared DISPLAY.  When its second character already
shows the alternate, the first receives a fresh copy instead."
  (let ((twin (ebox--display-twin display)))
    (if (= (length part) 1)
        (or (gethash part ebox--twin-strings)
            (puthash part (let ((copy (copy-sequence part)))
                            (put-text-property 0 1 'display twin copy)
                            copy)
                     ebox--twin-strings))
      (let ((copy (copy-sequence part)))
        (put-text-property 0 1 'display
                           (if (eq (get-text-property 1 'display part) twin)
                               (copy-sequence display)
                             twin)
                           copy)
        copy))))

(defun ebox--join-parts (parts)
  "Return the nonempty strings of PARTS as they compose one line.
PARTS is a tree: each element is a string or a nested list of parts, so a
node shares its children's cached parts without copying them.  Consecutive
characters carrying `eq' shared display specs alternate with their twins."
  (let ((kept nil) (last nil) (stack nil) (rest parts))
    (while (or rest stack)
      (if (null rest)
          (setq rest (pop stack))
        (let ((part (car rest)))
          (setq rest (cdr rest))
          (if (consp part)
              (progn (when rest (push rest stack))
                     (setq rest part))
            (let ((n (length part)))
              (when (> n 0)
                (let ((first (get-text-property 0 'display part)))
                  (when (and first (eq first last))
                    (setq part (ebox--twin-first part first))))
                (setq last (get-text-property (1- n) 'display part))
                (push part kept)))))))
    (nreverse kept)))

(defun ebox--join (parts)
  "Concatenate the strings PARTS into one composed line.
See `ebox--join-parts'."
  (let ((kept (ebox--join-parts parts)))
    (cond ((null kept) "")
          ((null (cdr kept)) (car kept))
          (t (apply #'concat kept)))))

(defun ebox--join-fresh (parts)
  "Return a new string composing PARTS, which the caller may modify.
See `ebox--join'."
  (let ((kept (ebox--join-parts parts)))
    (if (cdr kept) (apply #'concat kept) (copy-sequence (or (car kept) "")))))

(defun ebox-pixel-space (pixel-width)
  "Return a display space PIXEL-WIDTH pixels wide."
  (ebox--space (or pixel-width 0)))

(defun ebox-string-pixel-width (string)
  "Return the display pixel width of STRING's first line."
  (let* ((source (or string ""))
         (newline (string-search "\n" source)))
    (ebox--line-width (if newline (substring source 0 newline) source))))

(defun ebox-clear-cache ()
  "Clear pixel caches after font, theme or named face metrics change."
  (clrhash ebox--width-tables)
  (clrhash ebox--cluster-width-cache)
  (clrhash ebox--space-cache)
  (clrhash ebox--image-widths)
  (fillarray ebox--face-memo nil)
  (setq ebox--default-height-cache nil)
  (dolist (fn ebox--cache-clear-hooks)
    (funcall fn))
  (cl-incf ebox--width-epoch))

(defun ebox--reset-metrics (&rest _)
  "Reset measurement caches after a theme or frame font change."
  (ebox-clear-cache))

(when (boundp 'enable-theme-functions)
  (add-hook 'enable-theme-functions #'ebox--reset-metrics))
(when (boundp 'disable-theme-functions)
  (add-hook 'disable-theme-functions #'ebox--reset-metrics))
(when (boundp 'after-setting-font-hook)
  (add-hook 'after-setting-font-hook #'ebox--reset-metrics))

(provide 'ebox-measure)

;;; ebox-measure.el ends here
