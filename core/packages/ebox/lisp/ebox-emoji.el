;;; ebox-emoji.el --- Line-fitting fallback glyphs and async emoji helper -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Fits fallback glyphs taller than the body line box into one row by pinning
;; resolved fallback font families and scaling overflowing clusters.  On macOS
;; graphical frames, color emoji are rendered via a small native Swift helper
;; compiled asynchronously in the background when not yet cached on disk;
;; frames never block synchronously on `swiftc'.

;;; Code:

(require 'cl-lib)
(require 'ebox-text-metrics)
(require 'ebox-measure)

(defsubst ebox--fit-range-p (char)
  "Return non-nil when CHAR lies in a range of emoji and symbol fonts.
Emoji sequences take their font from later characters, so the font of
these characters alone does not decide."
  (and (>= char #x2000)
       (or (<= char #x2BFF)
           (memq char '(#x3030 #x303D #x3297 #x3299 #xFE0F))
           (and (>= char #x1F000) (<= char #x1FAFF)))))

(defvar ebox--tall-chars (make-char-table 'ebox-tall-chars)
  "Whether each character's font exceeds the default font: t or `no'.")

(defvar ebox--default-font-box nil
  "The default font's (ASCENT . DESCENT) in pixels, or nil before use.")

(defvar ebox--default-font-family nil
  "The default font's family string, or nil before use.")

(defun ebox--font-box (font)
  "Return FONT's (ASCENT . DESCENT) in pixels."
  (let ((info (query-font font)))
    (cons (aref info 4) (aref info 5))))

(defun ebox--tall-char-p (char)
  "Return non-nil when CHAR exceeds the default line or uses a fallback font.
Only graphical frames have fonts; elsewhere every row is one text line."
  (let ((known (aref ebox--tall-chars char)))
    (cond (known (eq known t))
          ((or noninteractive (not (display-graphic-p))) nil)
          (t
           (let* ((base-font (car-safe (internal-char-font nil ?0)))
                  (base (or ebox--default-font-box
                            (and base-font
                                 (setq ebox--default-font-box
                                       (ebox--font-box base-font)))))
                  (base-family
                   (or ebox--default-font-family
                       (and base-font
                            (setq ebox--default-font-family
                                  (let ((f (font-get base-font :family)))
                                    (and f (format "%s" f)))))))
                  (font (car-safe (internal-char-font nil char)))
                  (box (and font (ebox--font-box font)))
                  (tall (and base box (or (> (car box) (car base))
                                          (> (cdr box) (cdr base)))))
                  (foreign (and font base-family
                                (not (ebox--tm-cjk-char-p char))
                                (not (equal (let ((f (font-get font :family)))
                                              (and f (format "%s" f)))
                                            base-family))))
                  (candidate (and (or tall foreign) t)))
             (aset ebox--tall-chars char (if candidate t 'no))
             candidate)))))

(defsubst ebox--fit-candidate-p (char)
  "Return non-nil when CHAR may need fitting into the line."
  (and (>= char #x80)
       (or (ebox--fit-range-p char) (ebox--tall-char-p char))))

(defun ebox--next-fit-candidate (string start)
  "Return the index of the first fitting candidate in STRING from START."
  (let (found)
    (while (and (not found) start
                (setq start (string-match-p "[^\0-\177]" string start)))
      (if (ebox--fit-candidate-p (aref string start))
          (setq found start)
        (setq start (1+ start))))
    found))

(defun ebox--fit-candidate-string-p (string)
  "Return non-nil when STRING contains a character that may need fitting."
  (and (multibyte-string-p string)
       (ebox--next-fit-candidate string 0)))

(defvar ebox--fit-scales
  '(0.9 0.85 0.8 0.75 0.7 0.65 0.6 0.55 0.5 0.45 0.4 0.35 0.3)
  "Font scales tried, largest first, to fit a glyph taller than its line.
A glyph that no scale fits takes the last.")

(defun ebox--fit-spec (face scale)
  "Return the display spec painting FACE's glyph at SCALE of its height.
A `height' display spec is a factor of the default face, so the factor has
to carry the face's own size.  A bare factor would drop a heading to the
body size instead of shrinking it from where it was."
  (list 'height (/ (* (float (ebox--face-size face)) scale)
                   (max 1 (ebox--default-height)))))

(defvar ebox--family-faces (make-hash-table :test 'equal)
  "Interned (:family NAME) face plists keyed by font family string.")

(defun ebox--family-face (family)
  "Return the shared (:family FAMILY) face plist for FAMILY."
  (or (gethash family ebox--family-faces)
      (puthash family (list :family family) ebox--family-faces)))

(defun ebox--font-family-name (string)
  "Return the font family string Emacs resolves for STRING's first character."
  (let* ((buffer (or (ebox--ctx-measure-buffer) (current-buffer)))
         (window (with-current-buffer buffer (ebox--measuring-window)))
         (font (with-current-buffer buffer (font-at 0 window string)))
         (family (and font (font-get font :family))))
    (and family (format "%s" family))))

(defun ebox--base-font-family (face)
  "Return the font family string of ordinary Latin text under FACE, or nil."
  (let* ((hash (cdr (ebox--face-table face)))
         (cached (gethash 'base-family hash)))
    (if cached
        (and (stringp cached) cached)
      (let ((name (ebox--font-family-name
                   (if face (propertize "0" 'face face) "0"))))
        (puthash 'base-family (or name 'none) hash)
        name))))

(defun ebox--foreign-family (cluster face)
  "Return CLUSTER's resolved font family when it differs from FACE's base font."
  (let ((name (ebox--font-family-name
               (if face (propertize cluster 'face face) cluster))))
    (and name (not (equal name (ebox--base-font-family face))) name)))

(defun ebox--fit-row-height (cluster face scale &optional glyph-face)
  "Return the height of a row holding CLUSTER at SCALE beside text under FACE.
When GLYPH-FACE is non-nil, paint CLUSTER with it while the body probe keeps
FACE."
  (let ((glyph (propertize cluster 'face (or glyph-face face))))
    (when scale
      (put-text-property 0 (length glyph) 'display (ebox--fit-spec face scale) glyph))
    (cdr (ebox--measure-raw-size
          (concat (propertize ebox--line-probes 'face face) glyph)))))

;;;; Non-blocking macOS emoji helper

(defconst ebox--emoji-source
  (let ((base (or (and load-file-name
                       (not (string-suffix-p ".eln" load-file-name))
                       load-file-name)
                  (locate-library "ebox-emoji")
                  (locate-library "ebox")
                  buffer-file-name)))
    (when base
      (let* ((dir (file-name-directory base))
             (direct (expand-file-name "native/emoji/emoji-render.swift" dir)))
        (if (file-exists-p direct)
            direct
          (expand-file-name "../native/emoji/emoji-render.swift" dir)))))
  "Source of the macOS helper that renders color emoji images.")

(defvar ebox--emoji-directory (locate-user-emacs-file "ebox-emoji/")
  "Directory holding the compiled emoji helper and its rendered images.")

(defvar ebox--emoji-program nil
  "Emoji helper state: executable path string, `building', `off', or nil.")

(defvar ebox--emoji-build-hashes (make-hash-table :test 'equal)
  "Source hashes for which async compilation has already been started.")

(defvar ebox--emoji-build-process nil
  "Background `swiftc' process compiling the emoji helper, or nil.")

(defvar ebox--emoji-process nil
  "The running emoji helper process, or nil.")

(defun ebox--emoji-source-hash ()
  "Return the 12-character SHA1 prefix of `ebox--emoji-source'."
  (substring (with-temp-buffer
               (insert-file-contents-literally ebox--emoji-source)
               (secure-hash 'sha1 (current-buffer)))
             0 12))

(defun ebox--emoji-start-build (swiftc hash program)
  "Compile `ebox--emoji-source' asynchronously to PROGRAM using SWIFTC.
Runs at most once per HASH; returns nil so the caller falls back cleanly
during the current frame without blocking the UI thread."
  (unless (gethash hash ebox--emoji-build-hashes)
    (puthash hash t ebox--emoji-build-hashes)
    (make-directory ebox--emoji-directory t)
    ;; Images from an older helper may be drawn differently.
    (dolist (file (directory-files ebox--emoji-directory t
                                   "\\`emoji-render-\\|\\.png\\'"))
      (when (file-exists-p file)
        (delete-file file)))
    (let ((tmp (format "%s.%d.tmp" program (emacs-pid))))
      (setq ebox--emoji-program 'building
            ebox--emoji-build-process
            (make-process
             :name "ebox-emoji-build"
             :noquery t
             :connection-type 'pipe
             :command (list swiftc "-O" ebox--emoji-source "-o" tmp)
             :sentinel
             (lambda (proc _event)
               (unless (process-live-p proc)
                 (setq ebox--emoji-build-process nil)
                 (if (and (eq (process-status proc) 'exit)
                          (zerop (process-exit-status proc))
                          (file-executable-p tmp))
                     (progn
                       (rename-file tmp program t)
                       (setq ebox--emoji-program program)
                       (ebox-clear-cache)
                       (when (functionp ebox--refresh-all-mounts-fn)
                         (funcall ebox--refresh-all-mounts-fn)))
                   (when (file-exists-p tmp)
                     (delete-file tmp))
                   (setq ebox--emoji-program 'off))))))))
  nil)

(defun ebox--emoji-program ()
  "Return the precompiled emoji helper executable, or nil.
Never blocks synchronously on `swiftc': uses an already-compiled executable
immediately, otherwise starts a one-shot background compilation and returns
nil so the current frame falls back cleanly to text scaling."
  (cond
   ((stringp ebox--emoji-program) ebox--emoji-program)
   ((memq ebox--emoji-program '(off building)) nil)
   ((or (not (eq window-system 'ns))
        (not (and (stringp ebox--emoji-source)
                  (file-readable-p ebox--emoji-source))))
    (setq ebox--emoji-program 'off)
    nil)
   (t
    (let* ((hash (ebox--emoji-source-hash))
           (program (expand-file-name (format "emoji-render-%s" hash)
                                      ebox--emoji-directory)))
      (cond
       ((file-executable-p program)
        (setq ebox--emoji-program program))
       ((when-let* ((swiftc (executable-find "swiftc")))
          (ebox--emoji-start-build swiftc hash program)
          nil))
       (t
        (unless (eq ebox--emoji-program 'building)
          (setq ebox--emoji-program 'off))
        nil))))))

(defun ebox--emoji-render (size name text)
  "Render TEXT as SIZE-pixel image NAME through the helper; return success."
  (when-let* ((program (ebox--emoji-program)))
    (unless (process-live-p ebox--emoji-process)
      (when (processp ebox--emoji-process)
        (let ((old-buf (process-buffer ebox--emoji-process)))
          (when (buffer-live-p old-buf)
            (kill-buffer old-buf))))
      (setq ebox--emoji-process
            (make-process :name "ebox-emoji" :noquery t :connection-type 'pipe
                          :coding 'utf-8-unix
                          :buffer (generate-new-buffer " *ebox-emoji*")
                          :command (list program (expand-file-name
                                                  ebox--emoji-directory)))))
    (let ((process ebox--emoji-process))
      (with-current-buffer (process-buffer process)
        (erase-buffer)
        (process-send-string process (format "%d\t%s\t%s\n" size name text))
        (while (and (not (progn (goto-char (point-min)) (search-forward "\n" nil t)))
                    (accept-process-output process 2)))
        (string= (buffer-substring (point-min) (max (point-min) (1- (point))))
                 name)))))

(defun ebox--emoji-p (cluster)
  "Return non-nil when CLUSTER is drawn with a color emoji font."
  (cl-some (lambda (char)
             (or (= char #xFE0F) (and (>= char #x1F000) (<= char #x1FAFF))
                 (let ((font (car-safe (internal-char-font nil char))))
                   (and font (string-match-p "Emoji" (format "%s" (font-get font :family)))))))
           cluster))

(defun ebox--emoji-image (cluster height)
  "Return a HEIGHT-pixel square image of emoji CLUSTER, or nil."
  (when (and (ebox--emoji-p cluster) (image-type-available-p 'png))
    (let* ((size (* 2 height))
           (name (format "%s-%d" (mapconcat (lambda (c) (format "%x" c)) cluster "-")
                         size))
           (file (expand-file-name (concat name ".png") ebox--emoji-directory))
           (ascent (nth 2 (ebox--frame-metrics nil))))
      (when (and ascent (or (file-exists-p file) (ebox--emoji-render size name cluster)))
        (create-image file 'png nil :width height :height height
                      :ascent ascent :margin 0)))))

(defun ebox--fit-scaled (cluster face line family glyph-face)
  "Compute a line-height-scaled `(WIDTH DISPLAY . FAMILY)' entry for CLUSTER."
  (let* ((pinned (or family (ebox--foreign-family cluster face)))
         (gface (if (and pinned (not family))
                    (ebox--merge-face (ebox--family-face pinned) face)
                  glyph-face)))
    (cl-loop for (scale . more) on ebox--fit-scales
             when (or (null more)
                      (<= (ebox--fit-row-height cluster face scale gface) line))
             return (let ((spec (ebox--fit-spec face scale)))
                      (cons (car (ebox--measure-raw-size
                                  (propertize cluster 'face gface 'display spec)))
                            (cons spec pinned))))))

(defun ebox--fit (cluster face)
  "Return nil when CLUSTER needs no paint override, else (WIDTH DISPLAY . FAMILY).
DISPLAY, painted over CLUSTER, is a line-high emoji image, a `height' display
specification, or nil when only FAMILY must be pinned.  FAMILY is the foreign
font family string resolved during measurement so differently colored realized
faces paint the exact same fallback font."
  (unless (or noninteractive (not (display-graphic-p)))
    (let* ((hash (cdr (ebox--face-table face)))
           (fits (or (gethash 'fit hash)
                     (puthash 'fit (make-hash-table :test 'equal) hash)))
           (cached (gethash cluster fits)))
      (if cached
          (and (consp cached) cached)
        (let* ((line (ebox--face-line-height face))
               (cjk (ebox--tm-cjk-char-p (aref cluster 0)))
               (family (unless cjk (ebox--foreign-family cluster face)))
               (glyph-face (if family
                               (ebox--merge-face (ebox--family-face family) face)
                             face))
               (fit
                (cond
                 ((> (ebox--fit-row-height cluster face nil glyph-face) line)
                  (if-let* ((image (ebox--emoji-image cluster line)))
                      (cons line (cons image nil))
                    (ebox--fit-scaled cluster face line family glyph-face)))
                 (family
                  (cons (ebox--measure-raw (propertize cluster 'face glyph-face))
                        (cons nil family))))))
          (puthash cluster (or fit 'fits) fits)
          fit)))))

(defun ebox--fitted-width (cluster face)
  "Return CLUSTER's pixel width under FACE in its line-fitted form."
  (or (car (ebox--fit cluster face))
      (ebox--measure-raw (if face (propertize cluster 'face face) cluster))))

(defun ebox--clear-emoji-caches ()
  "Clear glyph-fitting and font-family caches."
  (clrhash ebox--family-faces)
  (setq ebox--tall-chars (make-char-table 'ebox-tall-chars)
        ebox--default-font-box nil
        ebox--default-font-family nil))

(setq ebox--fit-candidate-fn #'ebox--fit-candidate-p
      ebox--fit-candidate-string-fn #'ebox--fit-candidate-string-p
      ebox--fitted-width-fn #'ebox--fitted-width)
(cl-pushnew #'ebox--clear-emoji-caches ebox--cache-clear-hooks)

(provide 'ebox-emoji)

;;; ebox-emoji.el ends here
