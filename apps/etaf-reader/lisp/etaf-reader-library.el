;;; etaf-reader-library.el --- Library discovery and import -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ETAF contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Discovery and import are split behind one small parser contract so tests
;; and other frontends can replace the backend:
;;
;;   (list :scan    (lambda (directory) PLIST)      ; :books (...) :failed N
;;         :extract (lambda (path output) PLIST))   ; :out ... :cover ...
;;
;; The default parser calls the `ebook-parse' CLI (either on PATH or bundled
;; under `backends/ebook-parse/').  Import extracts a book into a per-book
;; cache directory (images and manifest) and writes the chapters into the
;; store; opening a book then never touches the file again.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'json)
(require 'etaf)
(require 'etaf-reader-theme)
(require 'etaf-reader-store)

(declare-function image-size "image.c" (spec &optional pixels frame))
(declare-function image-type-available-p "image.c" (type))

(defcustom etaf-reader-library-directories (list (expand-file-name "~/ebooks"))
  "Directories scanned for local ebooks."
  :type '(repeat directory)
  :group 'etaf-reader)

(defcustom etaf-reader-parser-command nil
  "Command prefix that runs the ebook parser, or nil to discover one.
A value ending in `.py' runs under `python3'; a bare command is executed
directly.  The parser must implement the `ebook-parse' CLI contract."
  :type '(choice (const :tag "Discover" nil) (repeat string))
  :group 'etaf-reader)

(defcustom etaf-reader-cache-directory
  (locate-user-emacs-file "etaf-reader/books")
  "Directory holding extracted book assets (covers and images)."
  :type 'directory
  :group 'etaf-reader)

;;; ---------------------------------------------------------------------------
;;; Default parser (ebook-parse CLI)
;;; ---------------------------------------------------------------------------

(defun etaf-reader--package-root ()
  "Return the root directory containing `etaf-reader.el'."
  (or (catch 'found
        (dolist (file (list (and load-file-name
                                 (not (string-suffix-p ".eln" load-file-name))
                                 load-file-name)
                            (locate-library "etaf-reader")))
          (when (stringp file)
            (let* ((dir (file-name-directory file))
                   (parent (and dir (file-name-directory (directory-file-name dir)))))
              (dolist (cand (list dir parent))
                (when (and cand
                           (file-exists-p (expand-file-name "backends/ebook-parse/ebook_parse.py" cand)))
                  (throw 'found cand)))))))
      default-directory))

(defun etaf-reader--discover-parser ()
  "Return the command prefix for the ebook parser.
Discovery order: `etaf-reader-parser-command', the `ETAF_READER_PARSER'
environment variable, an installed `ebook-parse' command on PATH, then the
bundled `backends/ebook-parse/ebook_parse.py' script."
  (let ((configured (or etaf-reader-parser-command
                        (let ((env (getenv "ETAF_READER_PARSER")))
                          (and env (not (string-empty-p env)) (list env))))))
    (cond
     (configured configured)
     ((executable-find "ebook-parse") (list (executable-find "ebook-parse")))
     (t
      (let ((script (expand-file-name
                     "backends/ebook-parse/ebook_parse.py"
                     (etaf-reader--package-root))))
        (when (file-readable-p script) (list "python3" script)))))))

(defconst etaf-reader--image-size-cache-limit 256
  "Maximum entries retained in `etaf-reader--image-size-cache'.")

(defvar etaf-reader--image-size-cache
  (etaf-list-cache-create :interval 86400)
  "Bounded `etaf-list-cache' storing `(WIDTH . HEIGHT)' by `(PATH . MTIME)'.")

(defvar etaf-reader--image-size-lru-keys nil
  "Most-recently-used key ring for `etaf-reader--image-size-cache'.")

(defvar etaf-reader--image-size-put-count 0
  "Writes into `etaf-reader--image-size-cache' since last compaction.")

(defsubst etaf-reader--hdr-u8 (idx)
  "Return unsigned byte at 0-based offset IDX in the current unibyte buffer."
  (char-after (1+ idx)))

(defsubst etaf-reader--hdr-u16be (idx)
  "Return 16-bit big-endian unsigned integer at 0-based offset IDX."
  (logior (ash (etaf-reader--hdr-u8 idx) 8)
          (etaf-reader--hdr-u8 (1+ idx))))

(defsubst etaf-reader--hdr-u16le (idx)
  "Return 16-bit little-endian unsigned integer at 0-based offset IDX."
  (logior (etaf-reader--hdr-u8 idx)
          (ash (etaf-reader--hdr-u8 (1+ idx)) 8)))

(defsubst etaf-reader--hdr-u24le (idx)
  "Return 24-bit little-endian unsigned integer at 0-based offset IDX."
  (logior (etaf-reader--hdr-u8 idx)
          (ash (etaf-reader--hdr-u8 (1+ idx)) 8)
          (ash (etaf-reader--hdr-u8 (+ idx 2)) 16)))

(defsubst etaf-reader--hdr-u32be (idx)
  "Return 32-bit big-endian unsigned integer at 0-based offset IDX."
  (+ (* (etaf-reader--hdr-u16be idx) 65536)
     (etaf-reader--hdr-u16be (+ idx 2))))

(defsubst etaf-reader--hdr-u32le (idx)
  "Return 32-bit little-endian unsigned integer at 0-based offset IDX."
  (+ (etaf-reader--hdr-u16le idx)
     (* (etaf-reader--hdr-u16le (+ idx 2)) 65536)))

(defun etaf-reader--hdr-valid-dims (width height)
  "Return `(WIDTH . HEIGHT)' when both dimensions are positive integers."
  (when (and (integerp width) (integerp height) (> width 0) (> height 0))
    (cons width height)))

(defun etaf-reader--probe-webp-buffer (size)
  "Parse WebP dimensions from the current unibyte buffer of length SIZE."
  (when (>= size 25)
    (let ((fourcc (buffer-substring-no-properties 13 17)))
      (cond
       ((and (equal fourcc "VP8 ") (>= size 30)
             (= (etaf-reader--hdr-u8 23) #x9d)
             (= (etaf-reader--hdr-u8 24) #x01)
             (= (etaf-reader--hdr-u8 25) #x2a))
        (etaf-reader--hdr-valid-dims
         (logand (etaf-reader--hdr-u16le 26) #x3fff)
         (logand (etaf-reader--hdr-u16le 28) #x3fff)))
       ((and (equal fourcc "VP8L") (= (etaf-reader--hdr-u8 20) #x2f))
        (let ((bits (etaf-reader--hdr-u32le 21)))
          (etaf-reader--hdr-valid-dims
           (1+ (logand bits #x3fff))
           (1+ (logand (ash bits -14) #x3fff)))))
       ((and (equal fourcc "VP8X") (>= size 30))
        (etaf-reader--hdr-valid-dims
         (1+ (etaf-reader--hdr-u24le 24))
         (1+ (etaf-reader--hdr-u24le 27))))))))

(defun etaf-reader--probe-jpeg-sof (path size)
  "Parse JPEG `SOFn' dimensions from current 4 KB header buffer for PATH."
  (let ((pos 2) (base 0) (limit size) (result nil) (done nil))
    (while (not done)
      (when (and (>= (+ pos 9) limit) (< (+ base pos) 65536))
        (let ((next-base (+ base pos)))
          (erase-buffer)
          (condition-case nil
              (insert-file-contents-literally path nil next-base (+ next-base 4096))
            (file-error (setq done t)))
          (setq base next-base pos 0 limit (buffer-size))))
      (if (or done (>= (1+ pos) limit) (/= (etaf-reader--hdr-u8 pos) #xff))
          (setq done t)
        (setq pos (1+ pos))
        (while (and (< pos limit) (= (etaf-reader--hdr-u8 pos) #xff))
          (setq pos (1+ pos)))
        (if (>= pos limit)
            (setq done t)
          (let ((marker (etaf-reader--hdr-u8 pos)))
            (setq pos (1+ pos))
            (cond
             ((memq marker '(#xd9 #xda #x00))
              (setq done t))
             ((or (= marker #xd8) (= marker #x01) (<= #xd0 marker #xd7))
              nil)
             ((>= (+ pos 1) limit)
              (setq done t))
             (t
              (let ((seg-len (etaf-reader--hdr-u16be pos)))
                (cond
                 ((< seg-len 2)
                  (setq done t))
                 ((and (<= #xc0 marker #xcf)
                       (not (memq marker '(#xc4 #xc8 #xcc))))
                  (when (>= (+ pos 6) limit)
                    (setq done t))
                  (unless done
                    (setq result (etaf-reader--hdr-valid-dims
                                  (etaf-reader--hdr-u16be (+ pos 5))
                                  (etaf-reader--hdr-u16be (+ pos 3)))
                          done t)))
                 (t
                  (setq pos (+ pos seg-len)))))))))))
    result))

(defun etaf-reader--probe-image-header (path)
  "Probe pixel `(WIDTH . HEIGHT)' from the first 64-4096 bytes of PATH."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (when (condition-case nil
              (progn (insert-file-contents-literally path nil 0 4096) t)
            (file-error nil))
      (let ((size (buffer-size)))
        (cond
         ;; PNG: 8-byte signature + 4-byte length + "IHDR" + 4B width + 4B height
         ((and (>= size 24)
               (equal (buffer-substring-no-properties 1 9)
                      "\211PNG\r\n\032\n")
               (equal (buffer-substring-no-properties 13 17) "IHDR"))
          (etaf-reader--hdr-valid-dims
           (etaf-reader--hdr-u32be 16)
           (etaf-reader--hdr-u32be 20)))
         ;; GIF: "GIF87a" or "GIF89a" + 2B LE width + 2B LE height
         ((and (>= size 10)
               (member (buffer-substring-no-properties 1 7)
                       '("GIF87a" "GIF89a")))
          (etaf-reader--hdr-valid-dims
           (etaf-reader--hdr-u16le 6)
           (etaf-reader--hdr-u16le 8)))
         ;; WebP: "RIFF" + 4B size + "WEBP" + ("VP8 " | "VP8L" | "VP8X")
         ((and (>= size 25)
               (equal (buffer-substring-no-properties 1 5) "RIFF")
               (equal (buffer-substring-no-properties 9 13) "WEBP"))
          (etaf-reader--probe-webp-buffer size))
         ;; JPEG: SOI 0xFF 0xD8 followed by segments up to SOF0..SOFF
         ((and (>= size 4)
               (= (etaf-reader--hdr-u8 0) #xff)
               (= (etaf-reader--hdr-u8 1) #xd8))
          (etaf-reader--probe-jpeg-sof path size)))))))

(defun etaf-reader--fallback-image-size (path)
  "Query graphical `image-size' for non-header-probed image formats at PATH."
  (when (and (plist-get (etaf-display-capabilities) :graphic)
             (fboundp 'create-image)
             (fboundp 'image-size)
             (fboundp 'image-type-from-file-header)
             (fboundp 'image-type-available-p))
    (when-let* ((type (condition-case nil
                          (image-type-from-file-header path)
                        (file-error nil)))
                ((not (memq type '(png gif webp jpeg))))
                ((image-type-available-p type))
                (spec (create-image path type))
                (dims (image-size spec t)))
      (when (and (consp dims) (> (car dims) 0) (> (cdr dims) 0))
        (cons (round (car dims)) (round (cdr dims)))))))

(defun etaf-reader--image-cache-get (key)
  "Look up KEY in `etaf-reader--image-size-cache'; return `(HIT . DIMS)' or nil."
  (unless etaf-reader--image-size-cache
    (setq etaf-reader--image-size-cache (etaf-list-cache-create :interval 86400)
          etaf-reader--image-size-lru-keys nil
          etaf-reader--image-size-put-count 0))
  (when-let* ((rows (etaf-list-cache-rows etaf-reader--image-size-cache key)))
    (setq etaf-reader--image-size-lru-keys
          (cons key (delete key etaf-reader--image-size-lru-keys)))
    (etaf-list-cache-touch etaf-reader--image-size-cache key)
    (car rows)))

(defun etaf-reader--image-cache-put (key dims)
  "Store DIMS under KEY in bounded 256-entry `etaf-reader--image-size-cache'."
  (let* ((lc etaf-reader--image-size-cache)
         (limit etaf-reader--image-size-cache-limit)
         (box (cons t dims))
         (keys (cons key (delete key etaf-reader--image-size-lru-keys))))
    (etaf-list-cache-put lc key (list box) 1)
    (setq etaf-reader--image-size-put-count
          (1+ etaf-reader--image-size-put-count))
    (while (> (length keys) limit)
      (let ((victim (car (last keys))))
        (setq keys (butlast keys))
        (etaf-list-cache-put lc victim nil 0)))
    (setq etaf-reader--image-size-lru-keys keys)
    (when (> etaf-reader--image-size-put-count (* 2 limit))
      (let ((fresh (etaf-list-cache-create :interval 86400)))
        (dolist (k (reverse keys))
          (when-let* ((rows (etaf-list-cache-rows lc k)))
            (etaf-list-cache-put fresh k rows 1)))
        (setq etaf-reader--image-size-cache fresh
              etaf-reader--image-size-put-count (length keys))))
    dims))

(defun etaf-reader--image-pixel-size (path)
  "Return cached pixel dimensions `(WIDTH . HEIGHT)' for image PATH, or nil."
  (when (and (stringp path) (file-readable-p path))
    (let* ((attrs (file-attributes path))
           (key (cons path (file-attribute-modification-time attrs)))
           (hit (etaf-reader--image-cache-get key)))
      (if hit
          (cdr hit)
        (etaf-reader--image-cache-put
         key (or (etaf-reader--probe-image-header path)
                 (etaf-reader--fallback-image-size path)))))))

(defvar etaf-reader--parser-service-cache nil
  "Cons of `(COMMAND . SERVICE)' caching the `etaf-cli-service' instance.")

(defun etaf-reader--parser-command-spec ()
  "Return `(EXECUTABLE . BASE-ARGS)' for the discovered parser, or signal."
  (let ((command (etaf-reader--discover-parser)))
    (unless command
      (signal 'etaf-reader-error
              (list "找不到电子书解析器：请安装 ebook-parse 或设置 etaf-reader-parser-command")))
    (let* ((program (car command))
           (rest (cdr command))
           (script-p (string-suffix-p ".py" program)))
      (if script-p
          (cons "python3" (cons program rest))
        (cons program rest)))))

(defun etaf-reader--parser-service ()
  "Return an `etaf-cli-service' for the discovered ebook parser."
  (let ((spec (etaf-reader--parser-command-spec)))
    (if (and etaf-reader--parser-service-cache
             (equal (car etaf-reader--parser-service-cache) spec)
             (etaf-cli-service-p (cdr etaf-reader--parser-service-cache)))
        (cdr etaf-reader--parser-service-cache)
      (when (and etaf-reader--parser-service-cache
                 (etaf-cli-service-p (cdr etaf-reader--parser-service-cache)))
        (etaf-cli-service-dispose (cdr etaf-reader--parser-service-cache)))
      (let* ((base-args (cdr spec))
             (svc (etaf-scope-run
                   (etaf-effect-scope :detached t :name 'etaf-reader-parser)
                   (lambda ()
                     (etaf-cli-service-create
                      :name "etaf-reader-parser"
                      :program (car spec)
                      :args-fn (lambda (args) (append base-args args))
                      :timeout-seconds 120
                      :decode-fn (lambda (stdout)
                                   (json-parse-string (string-trim stdout)
                                                      :object-type 'plist
                                                      :array-type 'list
                                                      :null-object nil
                                                      :false-object nil)))))))
        (setq etaf-reader--parser-service-cache (cons spec svc))
        svc))))

(defun etaf-reader--format-parser-failure (result)
  "Format an `etaf-cli-service' error RESULT as a readable reader error."
  (let ((status (plist-get result :status))
        (exit-code (plist-get result :exit))
        (stderr (string-trim (or (plist-get result :stderr) "")))
        (err (or (plist-get result :message) (plist-get result :error))))
    (cond
     ((eq status 'timeout) "解析器超时")
     ((eq status 'decode-error)
      (format "解析器输出不是 JSON：%s" (or err "")))
     (t
      (format "解析器失败（退出码 %s）：%s"
              (or exit-code status)
              (if (string-empty-p stderr) (or err "无输出") stderr))))))

(defun etaf-reader--run-parser (arguments)
  "Run the discovered parser synchronously with ARGUMENTS; return JSON plist.
Signals `etaf-reader-error' on failure.  Used by batch tests and headless APIs;
interactive UI flows use `etaf-reader--run-parser-async'."
  (let* ((svc (etaf-reader--parser-service))
         (result (etaf-cli-service-call-sync svc :args arguments)))
    (if (plist-get result :ok)
        (plist-get result :value)
      (signal 'etaf-reader-error
              (list (etaf-reader--format-parser-failure result))))))

(defun etaf-reader--run-parser-async (arguments on-success on-error &optional key)
  "Run the discovered parser asynchronously with ARGUMENTS via `etaf-cli-service'.
ON-SUCCESS receives the decoded JSON plist; ON-ERROR receives an error message
string.  Optional KEY supersedes earlier in-flight calls with the same key."
  (condition-case err
      (let ((svc (etaf-reader--parser-service)))
        (etaf-cli-service-call
         svc
         :args arguments
         :key key
         :on-success (lambda (value) (funcall on-success value))
         :on-error (lambda (res)
                     (unless (eq (plist-get res :status) 'cancelled)
                       (when on-error
                         (funcall on-error (etaf-reader--format-parser-failure res)))))))
    (etaf-reader-error
     (when on-error
       (funcall on-error (mapconcat (lambda (x) (format "%s" x)) (cdr err) " "))))))

(defvar etaf-reader-default-parser
  (list :scan (lambda (directory)
                (etaf-reader--run-parser (list "scan" directory)))
        :extract (lambda (path output)
                   (etaf-reader--run-parser (list "extract" path "--out" output
                                                  "--force")))
        :scan-async (lambda (directory on-success on-error)
                      (etaf-reader--run-parser-async
                       (list "scan" directory) on-success on-error
                       (list :scan directory)))
        :extract-async (lambda (path output on-success on-error)
                         (etaf-reader--run-parser-async
                          (list "extract" path "--out" output "--force")
                          on-success on-error
                          (list :extract path))))
  "Default parser implementation backed by the `ebook-parse' CLI.")

;;; ---------------------------------------------------------------------------
;;; Library operations
;;; ---------------------------------------------------------------------------

(defun etaf-reader--book-title (book)
  "Return BOOK's metadata title or its file name when metadata is blank."
  (let ((title (string-trim (or (plist-get book :title) ""))))
    (if (string-empty-p title)
        (if-let* ((path (plist-get book :path))) (file-name-base path) "未命名书籍")
      title)))

(defun etaf-reader--book-id (path)
  "Return the stable identity of the book at PATH."
  (secure-hash 'sha1 (file-truename (expand-file-name path))))

(defun etaf-reader--now ()
  "Return the current time as an integer."
  (floor (float-time)))

(defun etaf-reader--ingest-scan-report (report seen)
  "Persist scan REPORT's books into the store using SEEN table.
Return a plist with `:total', `:new', `:changed' and `:failed'."
  (let ((books (plist-get report :books))
        (failed (or (plist-get report :failed) 0))
        (new 0) (changed 0) (total 0))
    (dolist (row books)
      (let* ((path (expand-file-name (plist-get row :path)))
             (id (etaf-reader--book-id path))
             (existing (etaf-reader-store-book id))
             (mtime (or (plist-get row :mtime) 0))
             (size (or (plist-get row :size) 0))
             (unchanged (and existing
                             (equal (plist-get existing :mtime) mtime)
                             (equal (plist-get existing :size) size)
                             (> (or (plist-get existing :chapters) 0) 0))))
        (puthash id t seen)
        (setq total (1+ total))
        (unless unchanged
          (if existing (setq changed (1+ changed)) (setq new (1+ new))))
        (when (or (null existing) (not unchanged))
          (etaf-reader-store-put-book
           (list :id id
                 :title (or (plist-get row :title)
                            (file-name-base path))
                 :author (or (plist-get row :author) "")
                 :format (or (plist-get row :format) "")
                 :path path
                 :cover (or (plist-get existing :cover) "")
                 :chapters (if unchanged
                               (or (plist-get existing :chapters) 0)
                             (or (plist-get row :chapters) 0))
                 :chars (if unchanged
                            (or (plist-get existing :chars) 0)
                          (or (plist-get row :chars) 0))
                 :pages (or (plist-get row :pages) 0)
                 :size size
                 :mtime mtime
                 :added (or (plist-get existing :added) (etaf-reader--now))
                 :opened (or (plist-get existing :opened) 0))))))
    (list :total total :new new :changed changed :failed failed)))

(cl-defun etaf-reader-library-scan (&key parser directories)
  "Scan every library directory and store the discovered books.
PARSER defaults to `etaf-reader-default-parser', DIRECTORIES to
`etaf-reader-library-directories'.  Return a plist with `:total', `:new',
`:changed' and `:failed'.  A previously imported book keeps its reading state
when its file is unchanged; a changed file is marked for re-import."
  (let* ((parser (or parser etaf-reader-default-parser))
         (scan (plist-get parser :scan))
         (directories (or directories etaf-reader-library-directories))
         (seen (make-hash-table :test #'equal))
         (new 0) (changed 0) (failed 0) (total 0))
    (dolist (directory directories)
      (when (file-directory-p directory)
        (let ((part (etaf-reader--ingest-scan-report (funcall scan directory) seen)))
          (setq total (+ total (plist-get part :total))
                new (+ new (plist-get part :new))
                changed (+ changed (plist-get part :changed))
                failed (+ failed (plist-get part :failed))))))
    (list :total total :new new :changed changed :failed failed)))

(cl-defun etaf-reader-library-scan-async (&key parser directories on-success on-error)
  "Asynchronously scan DIRECTORIES with PARSER and call ON-SUCCESS with summary.
ON-ERROR receives a readable failure message string."
  (let* ((parser (or parser etaf-reader-default-parser))
         (scan-async (plist-get parser :scan-async))
         (dirs (cl-remove-if-not #'file-directory-p
                                 (or directories etaf-reader-library-directories)))
         (seen (make-hash-table :test #'equal))
         (store-file etaf-reader-store-file)
         (cache-dir etaf-reader-cache-directory)
         (total 0) (new 0) (changed 0) (failed 0))
    (if (not scan-async)
        (condition-case err
            (when on-success
              (funcall on-success
                       (etaf-reader-library-scan :parser parser :directories dirs)))
          (etaf-reader-error
           (when on-error
             (funcall on-error (mapconcat (lambda (x) (format "%s" x)) (cdr err) " ")))))
      (cl-labels
          ((step (remaining)
             (if (null remaining)
                 (when on-success
                   (funcall on-success
                            (list :total total :new new
                                  :changed changed :failed failed)))
               (funcall
                scan-async (car remaining)
                (lambda (report)
                  (let ((etaf-reader-store-file store-file)
                        (etaf-reader-cache-directory cache-dir))
                    (let ((part (etaf-reader--ingest-scan-report report seen)))
                      (setq total (+ total (plist-get part :total))
                            new (+ new (plist-get part :new))
                            changed (+ changed (plist-get part :changed))
                            failed (+ failed (plist-get part :failed)))))
                  (step (cdr remaining)))
                (lambda (msg)
                  (when on-error (funcall on-error msg)))))))
        (step dirs)))))

(defun etaf-reader--cache-book-directory (id)
  "Return the asset cache directory of book ID."
  (expand-file-name id etaf-reader-cache-directory))

(defun etaf-reader--json-encode (value)
  "Encode VALUE as JSON, keeping keyword-keyed plists as objects at any depth.
`json-encode' guesses alist vs plist; a list of block plists is ambiguous and
would be encoded as an alist, so the store writes blocks through this encoder."
  (cond
   ((null value) "null")
   ((eq value t) "true")
   ((stringp value) (json-encode value))
   ((numberp value) (number-to-string value))
   ((and (listp value) (keywordp (car value)))
    (let ((parts nil)
          (rest value))
      (while rest
        (let ((key (pop rest))
              (item (pop rest)))
          (push (format "%s:%s"
                        (json-encode (substring (symbol-name key) 1))
                        (etaf-reader--json-encode item))
                parts)))
      (format "{%s}" (mapconcat #'identity (nreverse parts) ","))))
   ((listp value)
    (format "[%s]" (mapconcat #'etaf-reader--json-encode value ",")))
   (t (json-encode (format "%s" value)))))

(defun etaf-reader--read-json-file (file)
  "Return the JSON object stored in FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (json-parse-buffer :object-type 'plist :array-type 'list
                       :null-object nil :false-object nil)))

(defun etaf-reader--finish-import (id path cache had-cache target report)
  "Finalize extracted book REPORT for ID/PATH into CACHE and the store."
  (let* ((out (or (plist-get report :out) (directory-file-name target)))
         (manifest (etaf-reader--read-json-file
                    (expand-file-name "manifest.json" out)))
         (chapters (plist-get manifest :chapters))
         (count 0))
    (when (and had-cache (file-directory-p cache))
      (delete-directory cache t))
    (unless (string= (directory-file-name (expand-file-name out))
                     (directory-file-name (expand-file-name cache)))
      (rename-file out cache t))
    (let (chapter-rows content-rows)
      (dolist (entry chapters)
        (let* ((file (expand-file-name (plist-get entry :file) cache))
               (chapter (etaf-reader--read-json-file file))
               (index (or (plist-get chapter :index) count))
               (chapter-id (format "%s#%d" id index)))
          (push (list :id chapter-id :book id :idx index
                      :title (or (plist-get chapter :title) "")
                      :chars (or (plist-get chapter :chars) 0))
                chapter-rows)
          (push (list :id chapter-id
                      :text (or (plist-get chapter :text) "")
                      :blocks (etaf-reader--json-encode
                               (or (plist-get chapter :blocks) [])))
                content-rows)
          (setq count (1+ count))))
      ;; One batch per table: a thousand-chapter book no longer pays a
      ;; Controller reload for every row (measured 7.7 s before).
      (etaf-reader-store-put-chapters (nreverse chapter-rows))
      (etaf-reader-store-put-contents (nreverse content-rows)))
    (etaf-reader-store-put-book
     (list :id id
           :title (or (plist-get manifest :title) (plist-get manifest :path))
           :author (or (plist-get manifest :author) "")
           :format (or (plist-get manifest :format) "")
           :path (or (plist-get manifest :path) path)
           :cover (or (plist-get manifest :cover) "")
           :chapters count
           :chars (or (plist-get manifest :chars) 0)
           :pages (or (plist-get manifest :pages) 0)
           :size (or (plist-get manifest :size) 0)
           :mtime (or (plist-get manifest :mtime) 0)
           :added (etaf-reader--now)
           :opened (etaf-reader--now)))
    count))

(defun etaf-reader--import-book-file (id path parser)
  "Extract the book at PATH and write its chapters under ID.
Return the number of chapters imported.  A previous extraction is replaced
only after the new one succeeded."
  (let* ((extract (plist-get parser :extract))
         (cache (etaf-reader--cache-book-directory id))
         (fresh (concat cache ".new"))
         (had-cache (file-directory-p cache))
         (target (if had-cache fresh cache)))
    (when (file-directory-p fresh)
      (delete-directory fresh t))
    (let ((report (funcall extract path (directory-file-name target))))
      (etaf-reader--finish-import id path cache had-cache target report))))

(defun etaf-reader-library-import (book &optional parser)
  "Import BOOK (a store row plist) and return it refreshed.
PARSER defaults to `etaf-reader-default-parser'.  Signals
`etaf-reader-error' when the file or the parser fails."
  (let* ((id (plist-get book :id))
         (path (plist-get book :path))
         (parser (or parser etaf-reader-default-parser)))
    (unless (and path (file-readable-p path))
      (signal 'etaf-reader-error (list (format "文件不可读：%s" path))))
    (etaf-reader--import-book-file id path parser)
    (or (etaf-reader-store-book id) book)))

(defun etaf-reader-library-import-async (book on-success &optional on-error parser)
  "Asynchronously import BOOK and pass the refreshed store row to ON-SUCCESS.
When PARSER lacks `:extract-async', falls back cleanly to synchronous import."
  (let* ((id (plist-get book :id))
         (path (plist-get book :path))
         (parser (or parser etaf-reader-default-parser))
         (extract-async (plist-get parser :extract-async))
         (store-file etaf-reader-store-file)
         (cache-dir etaf-reader-cache-directory))
    (cond
     ((not (and path (file-readable-p path)))
      (let ((msg (format "文件不可读：%s" path)))
        (if on-error (funcall on-error msg) (signal 'etaf-reader-error (list msg)))))
     ((not extract-async)
      (condition-case err
          (funcall on-success (etaf-reader-library-import book parser))
        (etaf-reader-error
         (when on-error
           (funcall on-error (mapconcat (lambda (x) (format "%s" x)) (cdr err) " "))))))
     (t
      (let* ((cache (etaf-reader--cache-book-directory id))
             (fresh (concat cache ".new"))
             (had-cache (file-directory-p cache))
             (target (if had-cache fresh cache)))
        (when (file-directory-p fresh)
          (delete-directory fresh t))
        (funcall
         extract-async path (directory-file-name target)
         (lambda (report)
           (let ((etaf-reader-store-file store-file)
                 (etaf-reader-cache-directory cache-dir))
             (condition-case err
                 (progn
                   (etaf-reader--finish-import id path cache had-cache target report)
                   (funcall on-success (or (etaf-reader-store-book id) book)))
               (error
                (when on-error
                  (funcall on-error (error-message-string err)))))))
         (lambda (msg)
           (when on-error (funcall on-error msg)))))))))

(defun etaf-reader-library-ensure (book &optional parser)
  "Import BOOK when its chapter rows are missing, then return it refreshed."
  (if (etaf-reader-store-chapters (plist-get book :id))
      (or (etaf-reader-store-book (plist-get book :id)) book)
    (etaf-reader-library-import book parser)))

(provide 'etaf-reader-library)
;;; etaf-reader-library.el ends here
