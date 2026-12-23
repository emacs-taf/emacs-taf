;;; etaf-ext-export-pdf.el --- Vector PDF & SVG export backend -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Drives `rsvg-convert -f pdf' to turn rendered SVG pages into multi-page or
;; single-page vector PDFs without any browser, Node.js or Python runtime,
;; writes standalone SVG files, and exposes the public `etaf-ext-export-doctor',
;; `etaf-ext-export-svg' and `etaf-ext-export-pdf' APIs.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-shell)
(require 'etaf-ext-core)
(require 'etaf-ext-runtime)
(require 'etaf-ext-export-color)
(require 'etaf-ext-export-snapshot)
(require 'etaf-ext-export-svg)

(defun etaf-ext-export--rsvg-executable ()
  "Return absolute path to `rsvg-convert' executable, or nil."
  (let ((prog (or (and (boundp 'etaf-ext-export-rsvg-convert-program)
                       etaf-ext-export-rsvg-convert-program)
                  "rsvg-convert")))
    (or (and (stringp prog) (executable-find prog))
        (and (equal prog "rsvg-convert")
             (cl-find-if #'file-executable-p
                         '("/opt/homebrew/bin/rsvg-convert"
                           "/usr/local/bin/rsvg-convert"
                           "/usr/bin/rsvg-convert"))))))

(defun etaf-ext-export--rsvg-install-hint ()
  "Return a concise platform-specific command to install `rsvg-convert'."
  (pcase system-type
    ('darwin "brew install librsvg")
    ('windows-nt "pacman -S mingw-w64-x86_64-librsvg (MSYS2)")
    (_ "apt install librsvg2-bin / dnf install librsvg2-tools")))

(defun etaf-ext-export--doctor-report ()
  "Return capability report plist matching `etaf-install-doctor'."
  (let* ((rsvg (etaf-ext-export--rsvg-executable))
         (hint (etaf-ext-export--rsvg-install-hint))
         (remedy (format "Install librsvg for PDF export (%s); live preview and SVG export need no external tools."
                         hint)))
    (list :package 'etaf-ext-export
          :ready (if rsvg t nil)
          :required (list (list "rsvg-convert (vector PDF backend)"
                                (if rsvg t nil) remedy))
          :optional nil)))

(defun etaf-ext-export--default-filename-from-meta (uri title extension)
  "Suggest an output path with EXTENSION from runtime URI and TITLE."
  (let* ((title (or title "etaf-page"))
         (from-file (and (stringp uri)
                         (not (string-match-p "\\`https?://" uri))
                         (file-exists-p uri)
                         uri))
         (dir (if from-file (file-name-directory from-file) default-directory))
         (stem (if from-file
                   (file-name-base from-file)
                 (let ((clean (replace-regexp-in-string
                               "[^A-Za-z0-9._\u4e00-\u9fff-]+" "-" title)))
                   (setq clean (string-trim clean "-+" "-+"))
                   (if (string-empty-p clean) "etaf-page" clean)))))
    (expand-file-name (concat stem "." extension) dir)))

(defun etaf-ext-export--default-filename-for-runtime (runtime extension)
  "Suggest an output path with EXTENSION for mounted RUNTIME."
  (let* ((meta (etaf-runtime-meta runtime))
         (buf (etaf-runtime-buffer runtime))
         (uri (plist-get meta :uri))
         (title (or (plist-get meta :title)
                    (and (buffer-live-p buf) (buffer-name buf)))))
    (etaf-ext-export--default-filename-from-meta uri title extension)))

(defun etaf-ext-export--prompt-output-path (runtime extension)
  "Prompt interactively for an output path with EXTENSION for RUNTIME.
Confirms before overwriting an existing file."
  (let* ((default-path (etaf-ext-export--default-filename-for-runtime
                        runtime extension))
         (dest (read-file-name (format "导出 %s 到: " (upcase extension))
                               (file-name-directory default-path)
                               default-path nil
                               (file-name-nondirectory default-path))))
    (when (and (file-exists-p dest)
               (not (y-or-n-p (format "文件 %s 已存在，是否覆盖？ "
                                      (file-name-nondirectory dest)))))
      (user-error "已取消导出"))
    dest))

(defun etaf-ext-export--open-file (path)
  "Open exported file PATH with the OS default viewer when interactive."
  (when (and (stringp path) (file-exists-p path) (not noninteractive))
    (cond
     ((and (eq system-type 'darwin) (executable-find "open"))
      (start-process "etaf-ext-export-open" nil "open" (expand-file-name path)))
     ((executable-find "xdg-open")
      (start-process "etaf-ext-export-open" nil "xdg-open"
                     (expand-file-name path)))
     (t
      (browse-url-of-file (expand-file-name path))))))

(defun etaf-ext-export--notify-exported (ctx result)
  "Publish export completion notification for RESULT via CTX or `etaf-notify'."
  (let* ((fmt (upcase (symbol-name (or (plist-get result :format) 'pdf))))
         (pages (or (plist-get result :pages) 1))
         (file (plist-get result :file))
         (title (format "已导出 %s（%d 页）" fmt pages))
         (actions (when (and (stringp file) (not noninteractive))
                    (list (list :id 'open
                                :label "打开文件"
                                :fn (lambda ()
                                      (etaf-ext-export--open-file file)))))))
    (if (and ctx (etaf-ext-context-p ctx)
             (etaf-ext-context 'etaf-ext-export (etaf-ext-ctx-runtime ctx)))
        (etaf-ext-notify ctx title :detail file :variant 'success
                         :actions actions)
      (etaf-notify title :app 'etaf-ext-export :detail file
                   :variant 'success :actions actions))))

(defun etaf-ext-export--write-svg-files (svg-pages output-file)
  "Write SVG-PAGES to OUTPUT-FILE (or numbered siblings when >1 page).
Return list of written file paths."
  (let* ((abs (expand-file-name output-file))
         (dir (file-name-directory abs))
         (base (file-name-sans-extension abs))
         (ext (or (file-name-extension abs) "svg"))
         (total (length svg-pages))
         (written nil))
    (when dir (make-directory dir t))
    (if (= total 1)
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (write-region (car svg-pages) nil abs nil 'silent))
          (setq written (list abs)))
      (cl-loop for svg in svg-pages
               for idx from 1
               for path = (format "%s-%02d.%s" base idx ext)
               do (let ((coding-system-for-write 'utf-8-unix))
                    (write-region svg nil path nil 'silent))
               do (push path written))
      (setq written (nreverse written)))
    written))

(defun etaf-ext-export--compile-pdf (svg-pages output-file)
  "Compile SVG-PAGES into a single vector PDF at OUTPUT-FILE via `rsvg-convert'."
  (let ((rsvg (etaf-ext-export--rsvg-executable)))
    (unless rsvg
      (signal 'etaf-ext-export-error
              (list (format "rsvg-convert not found; install librsvg (%s)"
                            (etaf-ext-export--rsvg-install-hint)))))
    (let* ((abs (expand-file-name output-file))
           (dir (file-name-directory abs))
           (tmp-dir (make-temp-file "etaf-ext-export-svg-" t))
           (svg-paths nil))
      (when dir (make-directory dir t))
      (unwind-protect
          (progn
            (cl-loop for svg in svg-pages
                     for idx from 1
                     for path = (expand-file-name (format "page-%04d.svg" idx)
                                                  tmp-dir)
                     do (let ((coding-system-for-write 'utf-8-unix))
                          (write-region svg nil path nil 'silent))
                     do (push path svg-paths))
            (setq svg-paths (nreverse svg-paths))
            (with-temp-buffer
              (let ((exit-code
                     (apply #'call-process rsvg nil t nil
                            "-f" "pdf" "-o" abs svg-paths)))
                (unless (eql exit-code 0)
                  (signal 'etaf-ext-export-error
                          (list (format "rsvg-convert failed (exit %s): %s"
                                        exit-code
                                        (string-trim (buffer-string))))))))
            (unless (and (file-exists-p abs)
                         (> (file-attribute-size (file-attributes abs)) 32))
              (signal 'etaf-ext-export-error
                      (list "Generated PDF file is empty or missing" abs)))
            (with-temp-buffer
              (set-buffer-multibyte nil)
              (insert-file-contents-literally abs nil 0 8)
              (unless (string-prefix-p "%PDF-" (buffer-string))
                (signal 'etaf-ext-export-error
                        (list "Output file does not have a valid PDF header"
                              abs))))
            abs)
        (when (file-directory-p tmp-dir)
          (delete-directory tmp-dir t))))))

;;;; Option Validation & Public Export Entrypoints

(defun etaf-ext-export--resolve-runtime (runtime)
  "Resolve mounted ETAF RUNTIME, signalling `etaf-ext-export-error' if absent.
When invoked inside the Export Preview workspace, targets its source runtime."
  (let ((rt (or runtime
                (etaf-current-runtime)
                (etaf-runtime-for-buffer (current-buffer)))))
    (when (and rt (etaf-runtime-mounted-p rt)
               (eq (plist-get (etaf-runtime-meta rt) :app)
                   'etaf-ext-export-preview))
      (let* ((st (etaf-app-state (etaf-runtime-buffer rt)))
             (src (and (listp st) (plist-get st :source-rt))))
        (setq rt src)))
    (unless (and rt (etaf-runtime-mounted-p rt))
      (signal 'etaf-ext-export-error
              (list "Current buffer is not a mounted ETAF page")))
    rt))

(defun etaf-ext-export--validate-options (page-mode theme)
  "Validate PAGE-MODE and THEME symbols, signalling `etaf-ext-export-error'."
  (unless (memq page-mode '(a4 letter single))
    (signal 'etaf-ext-export-error
            (list "Invalid page-mode (expected a4, letter or single)"
                  page-mode)))
  (unless (memq theme '(current light))
    (signal 'etaf-ext-export-error
            (list "Invalid theme (expected current or light)" theme))))

(defun etaf-ext-export--resolve-output-file (output-file runtime ext)
  "Return validated output path from OUTPUT-FILE for RUNTIME with EXT.
Prompts interactively when OUTPUT-FILE is nil on an interactive session."
  (cond
   ((and (null output-file) (not noninteractive))
    (etaf-ext-export--prompt-output-path runtime ext))
   ((and (stringp output-file) (not (string-empty-p output-file)))
    output-file)
   (t
    (signal 'etaf-ext-export-error
            (list "OUTPUT-FILE must be a non-empty file path")))))

(defun etaf-ext-export-doctor ()
  "Return capability report plist verifying `rsvg-convert' availability."
  (etaf-ext-export--doctor-report))

(cl-defun etaf-ext-export-svg
    (&optional output-file
     &key runtime
          (page-mode etaf-ext-export-default-page-layout)
          (theme etaf-ext-export-default-theme)
          (page-numbers etaf-ext-export-page-numbers)
          (margin etaf-ext-export-margin)
          (font-family etaf-ext-export-font-family))
  "Export mounted RUNTIME as standalone vector SVG file(s) at OUTPUT-FILE.
Accepts keyword options :RUNTIME, :PAGE-MODE, :THEME, :PAGE-NUMBERS, :MARGIN
and :FONT-FAMILY."
  (interactive)
  (etaf-ext-export--validate-options page-mode theme)
  (let* ((rt (etaf-ext-export--resolve-runtime runtime))
         (prompted (and (null output-file) (not noninteractive)))
         (dest (etaf-ext-export--resolve-output-file output-file rt "svg"))
         (ctx (etaf-ext-context 'etaf-ext-export rt))
         (snap (etaf-ext-export--snapshot-runtime
                rt :theme theme :font-family font-family))
         (rendered (etaf-ext-export--render-svg-pages
                    snap :page-mode page-mode :margin margin
                    :page-numbers page-numbers))
         (svg-pages (plist-get rendered :svg-pages))
         (written (etaf-ext-export--write-svg-files svg-pages dest))
         (result (list :file (car written)
                       :files written
                       :format 'svg
                       :pages (length svg-pages)
                       :page-mode page-mode
                       :theme theme
                       :lines (plist-get snap :line-count)
                       :images (length (plist-get snap :images)))))
    (when (or prompted (called-interactively-p 'interactive))
      (etaf-ext-export--notify-exported ctx result))
    result))

(cl-defun etaf-ext-export-pdf
    (&optional output-file
     &key runtime
          (page-mode etaf-ext-export-default-page-layout)
          (theme etaf-ext-export-default-theme)
          (page-numbers etaf-ext-export-page-numbers)
          (margin etaf-ext-export-margin)
          (font-family etaf-ext-export-font-family))
  "Export mounted RUNTIME to a zero-browser vector PDF at OUTPUT-FILE.
Accepts keyword options :RUNTIME, :PAGE-MODE, :THEME, :PAGE-NUMBERS, :MARGIN
and :FONT-FAMILY."
  (interactive)
  (etaf-ext-export--validate-options page-mode theme)
  (let* ((rt (etaf-ext-export--resolve-runtime runtime))
         (prompted (and (null output-file) (not noninteractive)))
         (dest (etaf-ext-export--resolve-output-file output-file rt "pdf"))
         (ctx (etaf-ext-context 'etaf-ext-export rt))
         (result
          (unwind-protect
              (progn
                (when ctx
                  (etaf-ext-set-activity
                   ctx (list :kind 'task :state 'active
                             :title "正在导出 PDF…"
                             :detail (file-name-nondirectory dest))))
                (let* ((snap (etaf-ext-export--snapshot-runtime
                              rt :theme theme :font-family font-family))
                       (rendered (etaf-ext-export--render-svg-pages
                                  snap :page-mode page-mode :margin margin
                                  :page-numbers page-numbers))
                       (svg-pages (plist-get rendered :svg-pages))
                       (pdf-path (etaf-ext-export--compile-pdf svg-pages dest))
                       (bytes (file-attribute-size (file-attributes pdf-path))))
                  (list :file pdf-path
                        :format 'pdf
                        :pages (length svg-pages)
                        :page-mode page-mode
                        :theme theme
                        :bytes bytes
                        :lines (plist-get snap :line-count)
                        :images (length (plist-get snap :images)))))
            (when ctx
              (etaf-ext-clear-activity ctx)))))
    (when (or prompted (called-interactively-p 'interactive))
      (etaf-ext-export--notify-exported ctx result))
    result))

(provide 'etaf-ext-export-pdf)
;;; etaf-ext-export-pdf.el ends here
