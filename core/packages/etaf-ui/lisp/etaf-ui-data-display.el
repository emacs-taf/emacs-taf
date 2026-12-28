;;; etaf-ui-data-display.el --- Metric, avatar and timeline ETAF Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Presentational data-display Components: Statistic, Avatar and Timeline.

;;; Code:

(require 'cl-lib)
(require 'xml)
(require 'etaf)
(require 'etaf-ui-primitives)

(defun etaf-ui--statistic-format (current target)
  "Format animated numeric CURRENT matching integer or float shape of TARGET."
  (if (not (numberp current))
      (etaf-ui--text-value current)
    (if (integerp target)
        (number-to-string (round current))
      (format "%.1f" (float current)))))

(etaf-define-component etaf-ui--animated-statistic (&key label value trend)
  "Render a metric card whose numeric VALUE rolls smoothly on the shared clock."
  :bindings
  ((value-prop (etaf-prop :value))
   (shown (etaf-transition
           (lambda () (etaf-ui--reactive-value (etaf-value value-prop)))
           :duration 0.28 :easing 'ease-out
           :name 'etaf-ui-statistic)))
  :render
  (let* ((target (etaf-ui--reactive-value value))
         (display (if (numberp target)
                      (etaf-ui--statistic-format (etaf-value shown) target)
                    (etaf-ui--text-value target))))
    (etaf-view
     (column :class "etaf-statistic" :item-gap '(lh 0)
       (etaf-ui-label :text label :variant 'muted)
       (box :class "etaf-statistic-value" (expr display))
       (expr (when (etaf-ui--reactive-value trend)
               (etaf-view (etaf-ui-label :text trend :variant 'success)))))))
  :styles
  (("&" :width stretch :padding ((lh 1) (ch 2))
        :background-color (etaf-theme-token :ui-panel-bg "#F6F7F9")
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#D9DDE3"))
   (".etaf-statistic-value"
    :font-weight bold
    :color (etaf-theme-token :ui-muted-fg "#687386"))))

(etaf-define-component etaf-ui-statistic (&key label value trend animated)
  "Render a metric as a small panel: a muted caption, the figure, a trend.
The panel owns its surface and spacing so a row of metrics lines up; the
caller decides the width."
  :validate
  (etaf-check-prop :trend trend
                   (or (null trend) (stringp trend)
                       (etaf-ref-p trend) (etaf-computed-p trend))
                   "a string, reactive source, or nil" 'etaf-ui-statistic)
  :render
  (if animated
      (etaf-view
       (etaf-ui--animated-statistic :label label :value value :trend trend))
    (etaf-view
     (column :class "etaf-statistic" :item-gap '(lh 0)
       (etaf-ui-label :text label :variant 'muted)
       (box :class "etaf-statistic-value"
            (expr (etaf-ui--text-value value)))
       (expr (when (etaf-ui--reactive-value trend)
               (etaf-view (etaf-ui-label :text trend :variant 'success)))))))
  :styles
  (("&" :width stretch :padding ((lh 1) (ch 2))
        :background-color (etaf-theme-token :ui-panel-bg "#F6F7F9")
        :border-width (px 1) :border-style solid
        :border-color (etaf-theme-token :ui-panel-border "#D9DDE3"))
   (".etaf-statistic-value"
    :font-weight bold
    :color (etaf-theme-token :ui-muted-fg "#687386"))))

(defvar etaf-ui--avatar-cache (make-hash-table :test #'equal)
  "Round avatar image descriptors keyed by their source and pixel size.")

(defun etaf-ui--avatar-columns (size lines)
  "Return the integer column count of avatar SIZE, LINES high."
  (cond ((natnump size) (max 1 size))
        ((and (consp size) (eq (car size) 'ch) (natnump (cadr size)))
         (max 1 (cadr size)))
        (t (* 2 lines))))

(defconst etaf-ui--avatar-max-photo-bytes (* 5 1024 1024)
  "Maximum avatar photo file size in bytes (5 MiB).")

(defun etaf-ui--avatar-photo (src)
  "Return (MIME . BASE64) for avatar photo SRC, or nil when unreadable."
  (let* ((descriptor (and (consp src) (eq (car src) 'image) (cdr src)))
         (file (if descriptor (plist-get descriptor :file) src))
         (data (and descriptor (plist-get descriptor :data)))
         (type (or (and descriptor (plist-get descriptor :type))
                   (and (stringp file) (image-supported-file-p file)))))
    (when (and (null data) (stringp file)
               (file-regular-p file) (file-readable-p file))
      (let ((size (file-attribute-size (file-attributes file))))
        (when (and (integerp size) (> size 0)
                   (<= size etaf-ui--avatar-max-photo-bytes))
          (setq data (with-temp-buffer
                       (set-buffer-multibyte nil)
                       (insert-file-contents-literally
                        file nil 0 etaf-ui--avatar-max-photo-bytes)
                       (buffer-string))))))
    (when (and (stringp data)
               (<= (string-bytes data) etaf-ui--avatar-max-photo-bytes)
               (memq type '(png jpeg gif webp svg)))
      (cons (format "image/%s" (if (eq type 'svg) "svg+xml" type))
            (base64-encode-string
             (if (multibyte-string-p data) (encode-coding-string data 'binary) data)
             t)))))

(defun etaf-ui--avatar-image (src initials foreground background columns lines)
  "Return a round avatar descriptor COLUMNS by LINES cells, or nil.
SRC is a photo source; without a readable photo, draw INITIALS in
FOREGROUND on a BACKGROUND circle."
  (when (and (display-images-p) (image-type-available-p 'svg))
    (let* ((cell (etaf-ui--canvas-cell))
           (cw (car cell)) (lh (cdr cell))
           (key (list src initials foreground background columns lines cw lh)))
      (or (gethash key etaf-ui--avatar-cache)
          (let* ((width (* columns cw)) (height (* lines lh))
                 (d (min width height)) (r (/ d 2.0))
                 (cx (/ width 2.0)) (cy (/ height 2.0))
                 (photo (and src (etaf-ui--avatar-photo src)))
                 (body
                  (if photo
                      (format "<defs><clipPath id='c'><circle cx='%s' cy='%s' r='%s'/></clipPath></defs><image x='%s' y='%s' width='%d' height='%d' preserveAspectRatio='xMidYMid slice' clip-path='url(#c)' xlink:href='data:%s;base64,%s'/>"
                              cx cy r (- cx r) (- cy r) d d
                              (xml-escape-string (car photo)) (cdr photo))
                    (format "<circle cx='%s' cy='%s' r='%s' fill='%s'/><text x='%s' y='%s' text-anchor='middle' dominant-baseline='central' font-family='%s' font-weight='bold' font-size='%s' fill='%s'>%s</text>"
                            cx cy r (xml-escape-string (format "%s" background))
                            cx cy
                            (xml-escape-string (or (face-attribute 'default :family nil t) "sans-serif"))
                            (round (* d (if (> (length initials) 1) 0.38 0.46)))
                            (xml-escape-string (format "%s" foreground))
                            (xml-escape-string initials)))))
            (when (> (hash-table-count etaf-ui--avatar-cache) 1024)
              (clrhash etaf-ui--avatar-cache))
            (puthash key
                     (list 'image :type 'svg
                           :data (format "<svg xmlns='http://www.w3.org/2000/svg' xmlns:xlink='http://www.w3.org/1999/xlink' width='%d' height='%d' viewBox='0 0 %d %d'>%s</svg>"
                                         width height width height body))
                     etaf-ui--avatar-cache))))))

(etaf-define-component etaf-ui-avatar (&key name initials src (size '(ch 5))
                                        (variant 'info) (lines 3) background
                                        (shape 'circle))
  "Render an AVATAR with caller-provided NAME tooltip text.
SRC is an optional photo file or image descriptor.  On graphical frames
SHAPE `circle' draws the photo, or the initials on a colored disc, as a
round image; `square' and text frames use an initials box.  LINES sets its
height; BACKGROUND replaces VARIANT's colors with white initials on it."
  :validate
  (etaf-check-prop :shape shape (memq shape '(circle square))
                   "circle or square" 'etaf-ui-avatar)
  :render
  (let* ((name (etaf-ui--text-value name))
         (initials (etaf-ui--text-value initials))
         (initials (if (string-empty-p initials)
                       (if (string-empty-p name) "?"
                         (upcase (substring name 0 (min 2 (length name)))))
                     initials)))
    (unless (and (integerp lines) (> lines 0))
      (signal 'wrong-type-argument (list 'natnump lines)))
    (let* ((columns (etaf-ui--avatar-columns size lines))
           (keys (etaf-ui--feedback-keys variant))
           (theme (and (eq shape 'circle) (etaf-ui--current-theme)))
           (resolved-bg (and (eq shape 'circle)
                             (or (and background
                                      (etaf-ui--resolve-color background theme))
                                 (etaf-ui--resolve-color (nth 1 keys) theme))))
           (resolved-fg (and (eq shape 'circle)
                             (if background "#FFFFFF"
                               (etaf-ui--resolve-color (nth 0 keys) theme))))
           (image (and (eq shape 'circle)
                       (etaf-ui--avatar-image
                        (etaf-ui--reactive-value src) initials
                        resolved-fg resolved-bg columns lines))))
      (if image
          (etaf-view
           (box :class "etaf-avatar circle" :role 'img :aria-label name
                :width (list 'ch columns) :height (list 'lh lines)
             (image :src image :columns columns :rows lines)))
        (let ((cls (concat "etaf-avatar square "
                           (symbol-name (or variant 'info))
                           (if background " custom-bg" " framed"))))
          (etaf-node
           'box
           (append
            (list :class cls :role 'img :aria-label name :width size
                  :height (list 'lh lines)
                  :padding-top (list 'lh (/ (1- lines) 2)))
            (when background (list :background-color background)))
           (list (etaf-node 'text nil (list initials))))))))
  :styles
  (("&" :flex-shrink 0)
   ("&.square"
    :box-sizing border-box :text-align center :font-weight bold
    :color (etaf-theme-token :ui-fg "#252A2E")
    :background-color (etaf-theme-token :ui-bg "#FFFDF8"))
   ("&.square.framed"
    :border-width (px 1) :border-style solid
    :border-color (etaf-theme-token :ui-border "#687386"))
   ("&.square.info"
    :color (etaf-theme-token :ui-info-fg "#155E75")
    :background-color (etaf-theme-token :ui-info-bg "#E0F2FE"))
   ("&.square.info.framed"
    :border-color (etaf-theme-token :ui-info-border "#38A3C7"))
   ("&.square.success"
    :color (etaf-theme-token :ui-success-fg "#2F6B43")
    :background-color (etaf-theme-token :ui-success-bg "#DCEBDD"))
   ("&.square.success.framed"
    :border-color (etaf-theme-token :ui-success-border "#6D8A73"))
   ("&.square.warning"
    :color (etaf-theme-token :ui-warning-fg "#8A4B08")
    :background-color (etaf-theme-token :ui-warning-bg "#FFF3D6"))
   ("&.square.warning.framed"
    :border-color (etaf-theme-token :ui-warning-border "#D99A2B"))
   ("&.square.danger"
    :color (etaf-theme-token :ui-danger-fg "#FF6B6B")
    :background-color (etaf-theme-token :ui-danger-bg "#FFF0F0"))
   ("&.square.danger.framed"
    :border-color (etaf-theme-token :ui-danger-border "#CF6A6A"))
   ("&.square.custom-bg" :color "#FFFFFF")))

(defun etaf-ui--dot-view (color)
  "Return a small round marker drawn in COLOR.
A text grid has no pixel-height box, so the dot is the glyph itself: it keeps
the line height and sits on the baseline the label uses."
  (etaf-node 'text (list :color color) (list "•")))

(defun etaf-ui--status-token (status)
  "Return the Theme colour STATUS names, or the accent colour."
  (pcase status
    ('success (etaf-theme-token :ui-success-fg "#15803D"))
    ('warning (etaf-theme-token :ui-warning-fg "#B45309"))
    ('danger (etaf-theme-token :ui-danger-fg "#B91C1C"))
    ('info (etaf-theme-token :ui-info-fg "#0369A1"))
    (_ (etaf-theme-token :ui-accent "#2563EB"))))

(defun etaf-ui--timeline-item (item index list-style)
  "Return timeline ITEM at INDEX rendered under LIST-STYLE.
The time sits below the content, the way a chronology reads: title, what
happened, when.  A continuous left rail runs down the timeline, with each
entry's dot or index anchored cleanly against the rail on its title row."
  (let* ((time (plist-get item :time))
         (status (plist-get item :status))
         ;; A caller may spell the badge as a plist: :text is what the badge
         ;; reads and :variant names the colour.  A bare symbol keeps its old
         ;; meaning, a colour name used as the badge's own text.
         (status-variant (if (and (consp status) (plist-get status :variant))
                             (plist-get status :variant)
                           status))
         (status-text (if (consp status) (plist-get status :text) status))
         (title (plist-get item :title))
         (content (plist-get item :content))
         (marker
          (pcase list-style
            ('decimal
             (etaf-view
              (etaf-ui-label :text (format "%d." index)
                             :variant 'muted)))
            ('bullet
             (etaf-ui--dot-view
              (if status-variant (etaf-ui--status-token status-variant)
                (etaf-theme-token :ui-accent "#2563EB"))))
            (_ nil))))
    (etaf-view
     (column :class "etaf-timeline-item" :width 'stretch
             :item-gap '(lh 0)
       (flex :class "etaf-timeline-body" :width 'stretch
             :gap '((lh 0) (ch 1)) :align-items 'center
         (expr marker)
         (etaf-ui-label :text title :variant 'strong)
         (expr (when status-text
                 (etaf-view (etaf-ui-badge
                             :text status-text
                             :variant (if (memq status-variant
                                                '(success warning danger info))
                                          status-variant
                                        'info))))))
       (expr
        (when content
          (etaf-node
           'box (list :width 'stretch
                      :padding-left (if (eq list-style 'none) '(ch 0) '(ch 2)))
           (list
            (cond ((functionp content) (funcall content))
                  ((stringp content)
                   (etaf-view (etaf-ui-label :text content :variant 'default))))))))
       (expr (when time
               (etaf-node
                'box (list :width 'stretch
                           :padding-left (if (eq list-style 'none) '(ch 0) '(ch 2)))
                (list (etaf-view
                       (etaf-ui-label :text time :variant 'muted))))))))))

(etaf-define-component etaf-ui-timeline
    (&key items (list-style 'bullet) (start 1))
  "Render chronological ITEMS with :title, :content and optional :time, :status.
Each item renders its marker, title and optional status badge on the title row,
followed by CONTENT and then TIME below the content.  LIST-STYLE (`bullet',
`decimal' or `none', default `bullet') picks the leading marker, with decimal
numbering starting at START.  When `:status' is given, it renders a badge after
the title and colours the bullet dot: a symbol uses its own name as badge text,
while a plist of `:text' and `:variant' sets label and colour separately.  When
`:status' is omitted, no badge is shown.  A CONTENT that is a function is called
for a View, so a caller can compose a whole block under the title."
  :validate
  (progn
    (etaf-check-prop :items items (and (proper-list-p items) items)
                     "a nonempty list of item plists" 'etaf-ui-timeline)
    (etaf-check-prop :list-style list-style (memq list-style '(decimal bullet none))
                     "decimal, bullet or none" 'etaf-ui-timeline)
    (etaf-check-prop :start start (and (integerp start) (>= start 0))
                     "a non-negative integer" 'etaf-ui-timeline))
  :render
  (etaf-view
   (column :class "etaf-timeline" :width 'stretch :item-gap '(lh 0)
     (expr
      (cl-loop
       for item in items
       for index from start
       collect (etaf-ui--timeline-item item index list-style)))))
  :styles
  ((".etaf-timeline-item"
    :border-left-width (px 1) :border-left-style solid
    :border-left-color (etaf-theme-token :ui-border "#CBD5E1")
    :padding ((lh 0) (ch 2) (lh 1) (ch 2)))))

(provide 'etaf-ui-data-display)
;;; etaf-ui-data-display.el ends here
