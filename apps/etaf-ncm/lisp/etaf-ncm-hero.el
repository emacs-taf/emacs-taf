;;; etaf-ncm-hero.el --- Cover artwork for the now-playing page -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; The now-playing page fills itself with one picture: the playing song's
;; artwork over a blurred copy of the same artwork, fading into the flat panel
;; that carries the track, the spectrum and the transport.  Both the picture and
;; the accent colour come from the cover file the player already downloaded, so
;; opening the page costs no network request.
;;
;; Every builder here fails open.  Without ffmpeg, or with an unreadable cover,
;; they return nil and the page falls back to the plain cover on the panel
;; colour.  The picture is cached under `etaf-ncm-state-directory' and keyed by
;; the cover's identity, which includes its modification time, so a new
;; download never shows the old blur.

;;; Code:

(require 'cl-lib)
(require 'color)
(require 'etaf)
(require 'etaf-ncm-service)

(defcustom etaf-ncm-hero-program "ffmpeg"
  "Program that builds the now-playing page's backdrop."
  :type 'string
  :group 'etaf-ncm)

(defconst etaf-ncm-hero--fade 0.34
  "Fraction of the picture's width that fades into the panel colour.
The picture stays visible on the left and reaches the flat panel colour at its
right edge, so the panel beside it continues the same colour without a seam.")

(defconst etaf-ncm-hero--fade-steps 80
  "Number of strips the fade is drawn with.
One strip per step keeps the gradient smooth before the closing blur; fewer
steps leave visible bands in a large window.")

(defconst etaf-ncm-hero--keep-days 7
  "Days a generated backdrop stays on disk before a new one replaces it.")

(defconst etaf-ncm-hero--max-cache-entries 64
  "Maximum cached hero accents and rendered blur backdrops kept in memory/disk.")

(defvar etaf-ncm-hero--accents (make-hash-table :test #'equal))
(defvar etaf-ncm-hero--accent-lc (etaf-list-cache-create :interval 300))
(defvar etaf-ncm-hero--accent-keys nil)
(defvar etaf-ncm-hero--accent-puts 0)
(defvar etaf-ncm-hero--accent-pending (make-hash-table :test #'equal))
(defvar etaf-ncm-hero--files (make-hash-table :test #'equal))
(defvar etaf-ncm-hero--file-lc (etaf-list-cache-create :interval 300))
(defvar etaf-ncm-hero--file-keys nil)
(defvar etaf-ncm-hero--file-puts 0)
(defvar etaf-ncm-hero--pending (make-hash-table :test #'equal))

(defun etaf-ncm-hero--delete-temp (tmp)
  "Best-effort delete of temporary or evicted render output TMP."
  (when (and (stringp tmp) (file-exists-p tmp))
    (condition-case nil (delete-file tmp) (file-error nil))))

(defun etaf-ncm-hero--lru-get (table lc-sym keys-sym key)
  "Lookup KEY in bounded TABLE and LC-SYM, promoting it in KEYS-SYM."
  (let ((lc (symbol-value lc-sym)))
    (when-let* ((val (or (gethash key table)
                         (car-safe (etaf-list-cache-rows lc key)))))
      (set keys-sym (cons key (delete key (symbol-value keys-sym))))
      (etaf-list-cache-touch lc key)
      val)))

(defun etaf-ncm-hero--lru-put (table lc-sym keys-sym puts-sym key value &optional delete-disk)
  "Insert VALUE under KEY in bounded TABLE/LC-SYM, evicting oldest beyond cap."
  (let ((lc (symbol-value lc-sym))
        (keys (cons key (delete key (symbol-value keys-sym))))
        (puts (1+ (symbol-value puts-sym)))
        (cap etaf-ncm-hero--max-cache-entries))
    (puthash key value table)
    (etaf-list-cache-put lc key (list value) 1)
    (while (> (length keys) cap)
      (let* ((victim (car (last keys))) (old-val (gethash victim table)))
        (setq keys (butlast keys))
        (remhash victim table)
        (etaf-list-cache-put lc victim nil 0)
        (when (and delete-disk (stringp old-val))
          (etaf-ncm-hero--delete-temp old-val))))
    (set keys-sym keys)
    (if (<= puts (* 2 cap))
        (set puts-sym puts)
      (let ((fresh (etaf-list-cache-create :interval 300)))
        (dolist (k (reverse keys))
          (when-let* ((v (gethash k table)))
            (etaf-list-cache-put fresh k (list v) 1)))
        (set lc-sym fresh)
        (set puts-sym (length keys))))
    value))

(defun etaf-ncm-hero--directory ()
  "Return the directory holding generated page backdrops."
  (expand-file-name "hero" etaf-ncm-state-directory))

(defun etaf-ncm-hero--identity (file)
  "Return FILE's identity as a string: its size and modification time.
A cached picture is only reused while the cover file behind it is unchanged."
  (let ((attributes (file-attributes file)))
    (format "%s-%s" (file-attribute-size attributes)
            (file-attribute-modification-time attributes))))

(defconst etaf-ncm-hero--version 11
  "Version of the picture this module draws.
Part of every cache key, so changing the recipe never serves an old backdrop.")

(defun etaf-ncm-hero--finish-accent (key hex)
  "Record sampled HEX (or nil) for KEY and notify queued callbacks."
  (when hex
    (etaf-ncm-hero--lru-put
     etaf-ncm-hero--accents 'etaf-ncm-hero--accent-lc
     'etaf-ncm-hero--accent-keys 'etaf-ncm-hero--accent-puts key hex))
  (let ((callbacks (nreverse (gethash key etaf-ncm-hero--accent-pending))))
    (remhash key etaf-ncm-hero--accent-pending)
    (dolist (cb callbacks)
      (when cb (funcall cb hex)))))

(defun etaf-ncm-hero--accent-sentinel (key buf)
  "Return a process sentinel finishing accent extraction for KEY from BUF."
  (lambda (proc _event)
    (when (memq (process-status proc) '(exit signal))
      (let ((hex (and (eq (process-status proc) 'exit)
                      (zerop (process-exit-status proc))
                      (buffer-live-p buf)
                      (with-current-buffer buf
                        (when (>= (buffer-size) 3)
                          (let ((px (buffer-substring-no-properties 1 4)))
                            (format "#%02x%02x%02x"
                                    (aref px 0) (aref px 1) (aref px 2))))))))
        (when (buffer-live-p buf) (kill-buffer buf))
        (etaf-ncm-hero--finish-accent key hex)))))

(defun etaf-ncm-hero--spawn-accent (key expanded)
  "Spawn an asynchronous ffmpeg process sampling EXPANDED for KEY."
  (let ((buf (generate-new-buffer " *etaf-ncm-hero-accent*")))
    (with-current-buffer buf (set-buffer-multibyte nil))
    (condition-case nil
        (make-process
         :name "etaf-ncm-hero-accent" :buffer buf :coding 'no-conversion
         :connection-type 'pipe :noquery t
         :command (list etaf-ncm-hero-program "-v" "error" "-i" expanded
                        "-vf" "scale=1:1" "-f" "rawvideo" "-pix_fmt" "rgb24" "-")
         :sentinel (etaf-ncm-hero--accent-sentinel key buf))
      (file-error
       (when (buffer-live-p buf) (kill-buffer buf))
       (etaf-ncm-hero--finish-accent key nil)))))

(defun etaf-ncm-hero-accent (file &optional callback)
  "Return FILE's cached average colour as a hex string, or sample asynchronously.
On a cache hit, invokes CALLBACK (when non-nil) immediately and returns the hex
string.  On a cache miss, launches a non-blocking `make-process' ffmpeg job,
populates the memory cache on exit, invokes CALLBACK with the hex string (or
nil on failure), and returns nil immediately without blocking the UI thread."
  (when (and (stringp file) (file-readable-p file)
             (executable-find etaf-ncm-hero-program))
    (let* ((expanded (expand-file-name file))
           (key (cons expanded (etaf-ncm-hero--identity expanded)))
           (cached (etaf-ncm-hero--lru-get
                    etaf-ncm-hero--accents 'etaf-ncm-hero--accent-lc
                    'etaf-ncm-hero--accent-keys key)))
      (if cached
          (progn
            (when callback (funcall callback cached))
            cached)
        (let ((existing (gethash key etaf-ncm-hero--accent-pending 'none)))
          (if (not (eq existing 'none))
              (when callback
                (puthash key (cons callback existing)
                         etaf-ncm-hero--accent-pending))
            (puthash key (when callback (list callback))
                     etaf-ncm-hero--accent-pending)
            (etaf-ncm-hero--spawn-accent key expanded)))
        nil))))

(defun etaf-ncm-hero--key (file width height panel direction area scale)
  "Return the cache key of a backdrop built from FILE at WIDTH by HEIGHT.
PANEL is the colour the picture fades into, DIRECTION the edge it fades on and
AREA where the sharp copy sits, so neither a palette change, a layout flip nor
a move of the artwork reuses the other picture."
  (secure-hash 'md5 (format "%d|%s|%s|%d|%d|%s|%s|%S|%s"
                            etaf-ncm-hero--version
                            (expand-file-name file)
                            (etaf-ncm-hero--identity file)
                            width height panel direction area scale)))

(defun etaf-ncm-hero--prune (directory)
  "Prune backdrops in DIRECTORY older than `etaf-ncm-hero--keep-days' or > 64."
  (when (file-directory-p directory)
    (let ((cutoff (time-subtract (current-time)
                                 (days-to-time etaf-ncm-hero--keep-days)))
          (kept nil))
      (dolist (file (directory-files directory t "\\.jpg\\'"))
        (when-let* ((attrs (file-attributes file)))
          (let ((mtime (file-attribute-modification-time attrs)))
            (if (time-less-p mtime cutoff)
                (etaf-ncm-hero--delete-temp file)
              (push (cons file (float-time mtime)) kept)))))
      (let ((excess (- (length kept) etaf-ncm-hero--max-cache-entries)))
        (when (> excess 0)
          (let ((sorted (sort kept (lambda (a b) (< (cdr a) (cdr b))))))
            (dotimes (i excess)
              (etaf-ncm-hero--delete-temp (car (nth i sorted))))))))))

(defun etaf-ncm-hero--luma (hex)
  "Return HEX's perceived lightness in 0..1, or nil when it is not a colour.
HEX is `#RRGGBB'; the filter receives the colour without its `#', which is why
the leading hash is optional here — reading only the hash form made every panel
look dark and the light host kept the dim slab."
  (when (and (stringp hex)
             (string-match-p "\\`#?[[:xdigit:]]\\{6\\}\\'" hex))
    (let ((v (string-to-number (substring hex (if (eq (aref hex 0) ?#) 1 0)) 16)))
      (/ (+ (* 0.299 (ash (logand v #xff0000) -16))
            (* 0.587 (ash (logand v #x00ff00) -8))
            (* 0.114 (logand v #x0000ff)))
         255.0))))

(defun etaf-ncm-hero--strips (width height start panel direction)
  "Return ffmpeg `drawbox' filters fading a WIDTH by HEIGHT picture into PANEL.
START is where the fade begins in pixels; DIRECTION is `right' for a panel
beside the picture or `down' for one beneath it.  Each step covers a slice of
the fade with the next alpha, so the stack reads as one gradient once the
closing blur runs."
  (cl-loop for index below etaf-ncm-hero--fade-steps
           for from = (/ (float index) etaf-ncm-hero--fade-steps)
           for to = (/ (float (1+ index)) etaf-ncm-hero--fade-steps)
           for a = (round (+ start (* (- (if (eq direction 'down) height width)
                                       start)
                                    from)))
           for b = (round (+ start (* (- (if (eq direction 'down) height width)
                                       start)
                                    to)))
           collect (if (eq direction 'down)
                       (format "drawbox=x=0:y=%d:w=iw:h=%d:color=0x%s@%.3f:t=fill"
                               a (max 1 (- b a)) panel to)
                     (format "drawbox=x=%d:y=0:w=%d:h=ih:color=0x%s@%.3f:t=fill"
                             a (max 1 (- b a)) panel to))))

(defun etaf-ncm-hero--art-rect (width height area)
  "Return the sharp picture's (X Y WIDTH HEIGHT) inside a hero of WIDTH by HEIGHT.
AREA is the (X Y WIDTH HEIGHT) region of the hero the cover centres in, or nil
for the whole picture.  The sharp copy keeps a margin of the region on every
side so the blurred copy still reads as the same artwork behind it."
  (pcase-let* ((`(,ax ,ay ,aw ,ah) (or area (list 0 0 width height)))
               (edge (round (min (* aw 0.82) (* ah 0.86))))
               (edge (max 32 (min edge (* 2 (round (min width height)))))))
    (list (+ ax (round (/ (- aw edge) 2)))
          (+ ay (round (/ (- ah edge) 2)))
          edge edge)))

(defun etaf-ncm-hero--grade (panel)
  "Return the ffmpeg filter that tints the backdrop for PANEL.
A dark host dims the cover so the words sit on it; a light host brightens and
desaturates it, because the same dim slab beside a white pane is a black band
the page cannot recover from."
  (if (> (or (etaf-ncm-hero--luma panel) 0) 0.5)
      "eq=brightness=0.42:saturation=0.35"
    "eq=brightness=-0.26:saturation=1.10"))

(defun etaf-ncm-hero--filter (width height panel direction area accent)
  "Return the ffmpeg filter graph for a WIDTH by HEIGHT backdrop in PANEL.
The background is the cover scaled to cover the page and blurred hard, the way
a poster behind the controls reads: one picture, no crop seam and no empty
band, and the artwork is never stretched.  A sharp copy of the whole cover sits
in AREA, an (X Y WIDTH HEIGHT) region or nil for the centre.  DIRECTION
(`right' or `down') fades the far edge into the flat PANEL colour where the
text begins."
  (let* ((panel (substring panel 1))
         (span (if (eq direction 'down) height width))
         (from (cond ((and area (< (nth 2 area) width))
                      (max 0.35 (- (/ (float (nth 2 area)) width) 0.10)))
                     ;; A long gradient, not a band: the picture darkens into
                     ;; the text colour over its last third, so the text sits on
                     ;; the artwork with no edge between them.
                     (t (- 0.66 etaf-ncm-hero--fade 0.0))))
         (start (round (* span from)))
         (art (etaf-ncm-hero--art-rect width height area)))
    (pcase-let ((`(,left ,top ,edge ,_) art))
      (format (concat "[0:v]split=2[bg][sharp];"
                      ;; The background is the whole cover, fitted and padded
                      ;; with its own average colour, then blurred as one
                      ;; picture: no crop, no stretch and no visible edge,
                      ;; because the page takes the artwork's colour outward
                      ;; instead of cutting the artwork away.
                      "[bg]scale=%d:%d:force_original_aspect_ratio=decrease,"
                      "pad=%d:%d:(ow-iw)/2:(oh-ih)/2:color=0x%s,"
                      "gblur=sigma=54," (etaf-ncm-hero--grade panel) "[blur];"
                      ;; The sharp copy is square, like the cover itself:
                      ;; scale up and crop to the square instead of fitting and
                      ;; padding, because `pad' refuses a canvas one pixel
                      ;; smaller than its input and killed the whole render.
                      "[sharp]scale=%d:%d:force_original_aspect_ratio=increase,"
                      "crop=%d:%d[art];"
                      "[blur][art]overlay=%d:%d:format=auto[mixed];"
                      "[mixed]%s[out]")
              width height width height (substring accent 1)
              edge edge edge edge
              left top
              (mapconcat #'identity
                         (etaf-ncm-hero--strips width height start panel direction)
                         ",")))))
(defun etaf-ncm-hero--finish-build (key result)
  "Cache RESULT (rendered file path or nil) for KEY and notify callbacks."
  (when (and result (file-readable-p result))
    (etaf-ncm-hero--lru-put
     etaf-ncm-hero--files 'etaf-ncm-hero--file-lc
     'etaf-ncm-hero--file-keys 'etaf-ncm-hero--file-puts key result t))
  (let ((callbacks (nreverse (gethash key etaf-ncm-hero--pending))))
    (remhash key etaf-ncm-hero--pending)
    (dolist (cb callbacks)
      (when cb (funcall cb result)))))

(defun etaf-ncm-hero--blur-sentinel (key tmp file)
  "Return a process sentinel promoting TMP to FILE for cache KEY."
  (lambda (proc _event)
    (when (memq (process-status proc) '(exit signal))
      (let ((rendered nil))
        (if (and (eq (process-status proc) 'exit)
                 (zerop (process-exit-status proc))
                 (file-readable-p tmp))
            (condition-case nil
                (progn (rename-file tmp file t) (setq rendered file))
              (file-error (etaf-ncm-hero--delete-temp tmp)))
          (etaf-ncm-hero--delete-temp tmp))
        (etaf-ncm-hero--finish-build key rendered)))))

(defun etaf-ncm-hero--build-async (key cover file width height panel direction area accent)
  "Render COVER into FILE asynchronously via `make-process' without blocking UI."
  (let ((dir (file-name-directory file))
        (tmp (format "%s.tmp.%d.jpg" file (emacs-pid))))
    (condition-case nil
        (progn
          (make-directory dir t)
          (make-process
           :name "etaf-ncm-hero-blur"
           :buffer nil
           :connection-type 'pipe
           :noquery t
           :command (list etaf-ncm-hero-program
                          "-v" "error" "-y" "-i" cover
                          "-vf" (etaf-ncm-hero--filter
                                 width height panel direction area accent)
                          "-frames:v" "1" "-q:v" "2" tmp)
           :sentinel (etaf-ncm-hero--blur-sentinel key tmp file)))
      (file-error
       (etaf-ncm-hero--delete-temp tmp)
       (etaf-ncm-hero--finish-build key nil)))))

(defun etaf-ncm-hero-file (cover width height panel direction &optional area scale callback)
  "Return a page backdrop from COVER at WIDTH by HEIGHT pixels in PANEL.
A backdrop already in memory or on disk returns immediately (and invokes
CALLBACK when given).  Otherwise, schedules an asynchronous `make-process'
ffmpeg render in the background, returns COVER immediately as an unblurred
placeholder so the UI thread never blocks, and invokes CALLBACK with the
blurred backdrop file once rendering finishes.  Returns nil when COVER is
unreadable, PANEL is not a hex colour, or ffmpeg is unavailable."
  (when (and (stringp cover) (file-readable-p cover)
             (stringp panel) (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" panel)
             (executable-find etaf-ncm-hero-program)
             (> width 16) (> height 16))
    (let* ((scale (max 1 (min 3 (or scale 1))))
           (scaled-area (and area (mapcar (lambda (v) (* (max 0 v) scale)) area)))
           (directory (etaf-ncm-hero--directory))
           (key (etaf-ncm-hero--key cover width height panel direction
                                    (and scaled-area
                                         (mapcar (lambda (v) (/ v scale)) scaled-area))
                                    scale))
           (cached (etaf-ncm-hero--lru-get
                    etaf-ncm-hero--files 'etaf-ncm-hero--file-lc
                    'etaf-ncm-hero--file-keys key))
           (file (expand-file-name (concat key ".jpg") directory)))
      (cond
       ((and cached (file-readable-p cached))
        (when callback (funcall callback cached))
        cached)
       ((file-readable-p file)
        (condition-case nil (set-file-times file) (file-error nil))
        (etaf-ncm-hero--lru-put
         etaf-ncm-hero--files 'etaf-ncm-hero--file-lc
         'etaf-ncm-hero--file-keys 'etaf-ncm-hero--file-puts key file t)
        (when callback (funcall callback file))
        file)
       (t
        (let ((existing (gethash key etaf-ncm-hero--pending 'none)))
          (if (not (eq existing 'none))
              (when callback
                (puthash key (cons callback existing) etaf-ncm-hero--pending))
            (puthash key (when callback (list callback)) etaf-ncm-hero--pending)
            (etaf-ncm-hero--prune directory)
            (let ((bw (* width scale))
                  (bh (* height scale)))
              (etaf-ncm-hero-accent
               cover
               (lambda (sampled)
                 (etaf-ncm-hero--build-async
                  key cover file bw bh panel direction scaled-area
                  (or sampled panel)))))))
        cover)))))

(provide 'etaf-ncm-hero)
;;; etaf-ncm-hero.el ends here
