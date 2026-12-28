;;; ekp-utils.el --- Utility functions and native bridge for EKP -*- lexical-binding: t; -*-

;; Copyright (C) 2024-2026 Kinney Zhang

;; Author: Kinney Zhang <vhkdzszh@gmail.com>

;; This file is NOT part of GNU Emacs.

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Resource lookup, font detection, box tokenization, and dynamic C module
;; lifecycle utilities for the Emacs Knuth-Plass (EKP) typesetting package.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'ekp-text-metrics)
(require 'ekp-hyphen)
(require 'ekp-params)

(defconst ekp-utils--load-file
  (or (and load-file-name
           (not (string-suffix-p ".eln" load-file-name))
           load-file-name)
      (locate-library "ekp")
      buffer-file-name)
  "Path to this file, or to the package main file as a fallback.
Native-compiled files live in a cache directory, so their own name says
nothing about where the package resources are.")

(defun ekp--root-dir ()
  "Return the resource root of this package.
The directory is chosen by looking for the bundled resources rather than
by trusting a single path, because a stale copy of this package in
`load-path' can otherwise win the lookup."
  (let* ((dir (and ekp-utils--load-file
                   (file-name-directory ekp-utils--load-file)))
         (parent (and dir (expand-file-name ".." dir)))
         (found (cond ((and dir (file-directory-p
                                 (expand-file-name "dictionaries" dir)))
                       dir)
                      ((and parent (file-directory-p
                                    (expand-file-name "dictionaries" parent)))
                       parent)
                      (dir)
                      (t default-directory))))
    (file-name-as-directory found)))

(defun ekp--load-dicts ()
  "Register bundled hyphenation dictionaries, if the directory exists.
A missing directory (e.g., an incomplete install) only disables
hyphenation; it must not break loading the package."
  (let ((dir (expand-file-name "dictionaries" (ekp--root-dir))))
    (if (file-directory-p dir)
        (ekp-hyphen--load-languages dir)
      (lwarn 'ekp :warning
             "Dictionary directory %s not found; hyphenation disabled" dir))))

(ekp--load-dicts)

;;;; Font Detection

;; GUI-only C function; absent in non-window-system builds (emacs-nox).
;; Call sites are guarded by `display-multi-font-p'.
(declare-function font-info "font.c" (name &optional frame))

(defun ekp--font-family (string &optional position)
  "Return font family name used to display STRING at POSITION.
Falls back to the default face family when no window-system font
information is available (batch mode, tty frames)."
  (let ((pos (or position 0)))
    (if-let* ((font (and (display-multi-font-p)
                         (stringp string)
                         (>= pos 0)
                         (< pos (length string))
                         (font-at pos nil string))))
        (format "%s" (font-get font :family))
      (let ((family (face-attribute 'default :family)))
        (if (stringp family) family (format "%s" family))))))

(defun ekp--font-monospace-p (font-family)
  "Return non-nil if FONT-FAMILY appears to be monospace.
Returns nil (unknown) when font information is unavailable."
  (when-let* ((font (and (display-multi-font-p)
                         (find-font (font-spec :family font-family))))
              (font-name (font-xlfd-name font)))
    (let ((type (nth 10 (split-string font-name "-" t))))
      (or (string= "m" type)
          (string= "c" type)
          (let ((info (font-info font-name)))
            (and info (> (length info) 11)
                 (= (aref info 7) (aref info 11))))))))

(defun ekp--get-latin-letter (string)
  "Return the first Latin letter (a-z or A-Z) in STRING, or nil if none."
  (let ((len (length string))
        (i 0)
        found)
    (while (and (< i len) (not found))
      (let ((char (aref string i)))
        (when (or (and (>= char ?a) (<= char ?z))
                  (and (>= char ?A) (<= char ?Z)))
          (setq found (substring string i (1+ i)))))
      (setq i (1+ i)))
    found))

(defun ekp--get-cjk-letter (string)
  "Return the first wide CJK character in STRING, or nil if none."
  (let ((len (length string))
        (i 0)
        found)
    (while (and (< i len) (not found))
      (let ((char (aref string i)))
        (when (and (> (char-width char) 1)
                   (ekp--tm-cjk-char-p char))
          (setq found (substring string i (1+ i)))))
      (setq i (1+ i)))
    found))

(defun ekp--monospace-p (string)
  "Return the font family of STRING's Latin letters when monospace.
Return nil when that font is not monospace, or the default face
family when STRING contains no Latin letter."
  (if-let* ((letter (ekp--get-latin-letter string))
            (font-family (ekp--font-family letter)))
      (when (ekp--font-monospace-p font-family)
        font-family)
    (face-attribute 'default :family)))

(defun ekp--merge-face-family (face family)
  "Merge FACE with fallback :family FAMILY, preserving height/weight."
  (let ((fallback (list :family family)))
    (cond
     ((null face) fallback)
     ((and (listp face) (not (keywordp (car face))))
      (append face (list fallback)))
     (t (list face fallback)))))

(defun ekp--word-spacing-pixel (string)
  "Return the pixel width of an inter-word space for STRING.
Use the blank glyph of STRING's Latin font while preserving face
attributes such as `:height' and `:weight'."
  (let* ((letter (ekp--get-latin-letter string))
         (font-family (or (ekp--monospace-p string)
                          (ekp--font-family letter)))
         (face (cond
                (letter (get-text-property 0 'face letter))
                ((> (length string) 0) (get-text-property 0 'face string)))))
    (ekp--measured-width
     (propertize " " 'face (ekp--merge-face-family face font-family)))))

(defun ekp--latin-font (string)
  "Return the font family used for STRING's Latin letters.
Fall back to the default face family when STRING has no Latin letter."
  (if-let* ((letter (ekp--get-latin-letter string)))
      (ekp--font-family letter)
    (face-attribute 'default :family)))

(defun ekp--cjk-font (string)
  "Return the font family used for STRING's CJK characters.
Fall back to the family of a sample CJK glyph when STRING has none."
  (if-let* ((letter (ekp--get-cjk-letter string)))
      (ekp--font-family letter)
    (ekp--font-family "牛")))

(defun ekp--param-set-default (string)
  "Compute and apply default spacing parameters based on STRING's font.
Does not mark parameters as explicit; each paragraph gets fresh defaults."
  (let* ((lws (max 1 (ekp--word-spacing-pixel string)))
         (mws (max 0 (- lws 1))))
    (ekp--param-apply lws (ceiling (/ (float lws) 2)) (ceiling (/ (float lws) 3))
                      mws (ceiling (/ (float mws) 2)) (ceiling (/ (float mws) 3))
                      0 ekp-default-cws-stretch-pixel 0)))

;;;; Box Tokenization

(defun ekp--flush-latin-word (parts boxes)
  "Join reversed Latin PARTS once and push the word to BOXES."
  (if parts (cons (apply #'concat (nreverse parts)) boxes) boxes))

(defun ekp--flush-cjk-char (parts boxes)
  "Join reversed CJK PARTS once and push the character to BOXES."
  (if parts (cons (apply #'concat (nreverse parts)) boxes) boxes))

(defun ekp--flush-spaces (parts boxes prev-state next-width)
  "Join reversed space PARTS and push them to BOXES based on context.
PREV-STATE: 1=latin, 2=CJK (previous content type).
NEXT-WIDTH: width class of next unit (1=latin, >=2=CJK/wide)."
  (when parts
    (let ((spaces (apply #'concat (nreverse parts)))
          (cjk-involved (or (= prev-state 2) (>= next-width 2))))
      (cond
       ((null boxes)
        (setq boxes (cons spaces boxes)))
       (cjk-involved
        (setq boxes (cons spaces boxes)))
       ((or (text-property-not-all
             0 (length spaces) 'ekp-no-break nil spaces)
            (text-property-not-all
             0 (length spaces) 'ekp--literal-spacing nil spaces))
        (setq boxes (cons spaces boxes)))
       ((and (= (length spaces) 1)
             (= (aref spaces 0) ?\s))
        nil)
       (t
        (setq boxes (cons spaces boxes))))))
  boxes)

(defun ekp--flush-trailing-spaces (parts boxes)
  "Join reversed trailing space PARTS once and push them to BOXES."
  (if parts
      (cons (apply #'concat (nreverse parts)) boxes)
    boxes))

(defun ekp--handle-latin-char (str state latin-word cjk-char boxes)
  "Handle a latin (width=1) character STR.
STATE is the current mode; LATIN-WORD, CJK-CHAR and BOXES are the
accumulators.  Return (new-state new-latin-word new-cjk-char new-boxes)."
  (if (= state 1)
      (list 1 (cons str latin-word) nil boxes)
    (list 1 (list str) nil (ekp--flush-cjk-char cjk-char boxes))))

(defun ekp--handle-cjk-char (str state latin-word cjk-char boxes)
  "Handle a CJK (width=2) character STR.
STATE is the current mode; LATIN-WORD, CJK-CHAR and BOXES are the
accumulators.  Return (new-state new-latin-word new-cjk-char new-boxes)."
  (if (= state 1)
      (list 2 nil (list str) (ekp--flush-latin-word latin-word boxes))
    (list 2 nil (list str) (ekp--flush-cjk-char cjk-char boxes))))

(defun ekp--cluster-step (string idx len)
  "Return exclusive end index of the token unit at IDX in STRING before LEN.
Steps by grapheme cluster for visible non-whitespace characters so
multi-codepoint emoji sequences stay atomic."
  (let ((char (aref string idx)))
    (if (or (memq char '(?\s ?\t ?\n ?\r ?\f))
            (= (char-width char) 0)
            (string-blank-p (substring string idx (1+ idx))))
        (1+ idx)
      (ekp--tm-cluster-end string idx len))))

(defun ekp--cluster-state (char)
  "Return box state (1=latin, 2=wide/CJK/emoji) for cluster head CHAR."
  (if (or (> (char-width char) 1)
          (ekp--tm-regional-indicator-p char))
      2
    1))

(defun ekp--split-to-boxes (string)
  "Split STRING into typographic boxes.
Latin words become single boxes; CJK chars and multi-codepoint emoji
clusters are individual atomic boxes.  Whitespace runs are preserved
as separate boxes.  Kinsoku is enforced later via per-gap break
permissions, not by merging boxes."
  (if (string-blank-p string)
      (vector string)
    (let ((len (length string))
          (idx 0)
          (state (ekp--cluster-state (aref string 0)))
          (prev-state 1)
          latin-word cjk-char spaces boxes)
      (while (< idx len)
        (let* ((next (ekp--cluster-step string idx len))
               (str (substring string idx next))
               (char (aref string idx))
               (width (string-width str)))
          (cond
           ((and (= 0 width)
                 (not (string-blank-p str))
                 (ekp--tm-zero-width-attaching-p char))
            (cond
             (latin-word (push str latin-word))
             (cjk-char (push str cjk-char))
             (spaces (push str spaces))
             (boxes
              (if (= prev-state 2)
                  (setq cjk-char (list str (pop boxes)) state 2)
                (setq latin-word (list str (pop boxes)) state 1)))
             (t (setq latin-word (list str) state 1))))
           ((or (string-blank-p str) (= 0 width))
            (when cjk-char
              (setq boxes (ekp--flush-cjk-char cjk-char boxes)
                    prev-state 2
                    cjk-char nil))
            (when latin-word
              (setq boxes (ekp--flush-latin-word latin-word boxes)
                    prev-state 1
                    latin-word nil))
            (push str spaces))
           (t
            (let ((unit-state (ekp--cluster-state char)))
              (setq boxes (ekp--flush-spaces spaces boxes prev-state unit-state)
                    spaces nil)
              (pcase-let ((`(,s ,lw ,cc ,bx)
                           (if (= 1 unit-state)
                               (ekp--handle-latin-char
                                str state latin-word cjk-char boxes)
                             (ekp--handle-cjk-char
                              str state latin-word cjk-char boxes))))
                (setq state s latin-word lw cjk-char cc boxes bx)))))
          (setq idx next)))
      (setq boxes (ekp--flush-cjk-char cjk-char boxes))
      (setq boxes (ekp--flush-latin-word latin-word boxes))
      (setq boxes (ekp--flush-trailing-spaces spaces boxes))
      (vconcat (nreverse boxes)))))

;;;; C Module Support

(defvar ekp-c-module-loaded nil
  "Non-nil if C module is loaded.")

(defvar ekp--loaded-temp-module nil
  "Temp dynamic module copy loaded by `ekp--module-reload', cleaned on exit.")

(defun ekp--cleanup-temp-module ()
  "Clean up C module resources and any temp copy left by `ekp--module-reload'."
  (when (fboundp 'ekp-c-cleanup)
    (ekp-c-cleanup))
  (setq ekp-c-module-loaded nil)
  (when (and ekp--loaded-temp-module (file-exists-p ekp--loaded-temp-module))
    (condition-case nil (delete-file ekp--loaded-temp-module) (file-error nil))
    (setq ekp--loaded-temp-module nil)))

(add-hook 'kill-emacs-hook #'ekp--cleanup-temp-module)

;; Defined by the dynamic module (native/ekp.dylib | .so | .dll)
(declare-function ekp-c-init "ext:ekp")
(declare-function ekp-c-cleanup "ext:ekp")
(declare-function ekp-c-version "ext:ekp")
(declare-function ekp-c-thread-count "ext:ekp")

(defconst ekp-c-module-required-version "1.6"
  "Minimum C module version compatible with this Elisp code.")

(defun ekp--module-reload (module)
  "Load MODULE, copying to a cleaned temp file only when reloading live."
  (when (fboundp 'ekp-c-cleanup)
    (ekp-c-cleanup))
  (if (not ekp-c-module-loaded)
      (module-load module)
    (ekp--cleanup-temp-module)
    (let ((tmpfile (make-temp-file (file-name-nondirectory module))))
      (copy-file module tmpfile t)
      (setq ekp--loaded-temp-module tmpfile)
      (module-load tmpfile))))

(defun ekp--native-cache-file ()
  "Return the unified user-cache path for the prebuilt EKP C module."
  (let ((cache-root
         (or (and (boundp 'etaf-install-native-directory)
                  etaf-install-native-directory)
             (expand-file-name
              "emacs-taf/native"
              (or (let ((xdg (getenv "XDG_CACHE_HOME")))
                    (and xdg (not (string-empty-p xdg)) xdg))
                  (expand-file-name "~/.cache")))))
        (filename (cond ((eq system-type 'darwin) "ekp.dylib")
                        ((eq system-type 'windows-nt) "ekp.dll")
                        (t "ekp.so"))))
    (expand-file-name
     filename
     (expand-file-name (concat "ekp/" ekp-c-module-required-version)
                       cache-root))))

(defun ekp--c-module-dir ()
  "Return the C module directory."
  (when-let* ((root-dir (ekp--root-dir)))
    (expand-file-name "native" root-dir)))

(defun ekp--c-module-file ()
  "Return path to compiled C module, checking checkout `native/' then cache."
  (let* ((module-dir (ekp--c-module-dir))
         (filename (cond ((eq system-type 'darwin) "ekp.dylib")
                         ((eq system-type 'windows-nt) "ekp.dll")
                         (t "ekp.so")))
         (local (and module-dir (expand-file-name filename module-dir)))
         (cached (ekp--native-cache-file)))
    (cond
     ((and local (file-exists-p local)) local)
     ((and cached (file-exists-p cached)) cached)
     (t local))))

(defun ekp--c-build-finished (profile process _event)
  "Handle completion of PROCESS building C PROFILE."
  (when (memq (process-status process) '(exit signal))
    (if (and (eq (process-status process) 'exit)
             (= (process-exit-status process) 0))
        (condition-case error-data
            (progn
              (ekp-c-module-load)
              (kill-buffer (process-buffer process))
              (message "EKP C %s build succeeded" profile))
          (error
           (display-buffer (process-buffer process))
           (message "EKP C build loaded unsuccessfully: %s"
                    (error-message-string error-data))))
      (display-buffer (process-buffer process))
      (message "EKP C %s build failed (status %d)"
               profile (process-exit-status process)))))

;;;###autoload
(defun ekp-c-module-load ()
  "Load EKP C module if available.
Refuses to enable a module older than
`ekp-c-module-required-version' (rebuild with make)."
  (interactive)
  (let ((file (ekp--c-module-file)))
    (if (and file (file-exists-p file))
        (progn
          (ekp--module-reload file)
          (when (and (fboundp 'ekp-c-init) (fboundp 'ekp-c-version))
            (let ((ver (ekp-c-version)))
              (if (version< ver ekp-c-module-required-version)
                  (progn
                    (setq ekp-c-module-loaded nil)
                    (message
                     (concat "ekp-c module version %s is too old (need %s+). "
                             "Run M-x etaf-install-native (or 'make' in native/) "
                             "to update; falling back to Elisp.")
                     ver ekp-c-module-required-version))
                (ekp-c-init)
                (setq ekp-c-module-loaded t)
                (message "ekp-c module loaded (version %s, %d threads)"
                         ver (ekp-c-thread-count))))))
      (message
       (concat "C module not found. Run M-x etaf-install-native (select ekp) "
               "or M-x ekp-c-module-build.")))))

;;;###autoload
(defun ekp-c-module-build (&optional profile)
  "Build the C module with make using PROFILE.
PROFILE is one of `portable', `native', `debug', or `sanitize';
the default is `portable'."
  (interactive
   (list
    (intern
     (completing-read "C build profile: "
                      '("portable" "native" "debug" "sanitize")
                      nil t nil nil "portable"))))
  (setq profile (or profile 'portable))
  (unless (memq profile '(portable native debug sanitize))
    (user-error "Unknown EKP C build profile: %S" profile))
  (let* ((module-dir (ekp--c-module-dir))
         (makefile (and module-dir
                        (expand-file-name "Makefile" module-dir)))
         (make (executable-find "make")))
    (unless (and makefile (file-exists-p makefile))
      (user-error "Makefile not found in native/ directory"))
    (unless make
      (user-error "The make executable is not available"))
    (let* ((default-directory (file-name-as-directory module-dir))
           (buffer (generate-new-buffer "*ekp-c-build*")))
      (make-process
       :name (generate-new-buffer-name "ekp-c-build")
       :buffer buffer
       :command (list make (format "PROFILE=%s" profile))
       :noquery t
       :sentinel (apply-partially #'ekp--c-build-finished profile)))))

(provide 'ekp-utils)

;;; ekp-utils.el ends here
