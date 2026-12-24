;;; etaf-org-model-links.el --- Link targets, media lightbox, workspace ID index and peek dialog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Link target dispatch, bounded O(1) per-workspace `id:'/`roam:'/`denote:'
;; index cache (15s TTL + `(count . max-mtime)' validation + single-pass `rg'
;; and async session warm), media lightbox gallery, and floating peek dialog.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-model-nav)
(require 'etaf-org-model-media)

(declare-function org-id-find "org-id" (id &optional markerp))

(defconst etaf-org--link-index-ttl 15.0
  "Seconds a workspace link index entry stays fresh before mtime recheck.")

(defconst etaf-org--link-index-max-roots 32
  "Maximum workspace roots retained in `etaf-org--workspace-link-index'.")

(defvar etaf-org--workspace-link-index (make-hash-table :test #'equal)
  "Bounded per-workspace link index cache keyed by canonical workspace root.")

(defvar etaf-org--workspace-link-warming (make-hash-table :test #'equal)
  "Workspace roots with an active async `rg' warm job in flight.")

(defun etaf-org--open-url (url)
  "Open URL in the system browser."
  (browse-url url))

(defun etaf-org--open-file (path)
  "Open PATH with the operating system's default application."
  (let ((opener (pcase system-type
                  ('darwin "open")
                  ('gnu/linux "xdg-open")
                  (_ nil))))
    (if (and path opener (executable-find opener))
        (call-process opener nil 0 nil path)
      (find-file-other-window path))))

(defun etaf-org--activate-media (session kind path &optional caption loop-p start-position)
  "Handle media activation for KIND (`image'/`animation'/`video'/`audio') at PATH."
  (let ((cb (plist-get session :on-media)))
    (unless (and (functionp cb) (funcall cb kind path))
      (if (etaf-org--open-lightbox session path caption kind loop-p start-position)
          t
        (if (etaf-doc-cache-http-url-p path)
            (etaf-org--open-url path)
          (etaf-org--open-file path))))))

(defun etaf-org--section-by-title (session title)
  "Return SESSION's section id whose plain title matches TITLE."
  (cl-loop for entry in (etaf-org-outline session)
           when (equal (nth 1 entry) title)
           return (nth 2 entry)))

;;; ---------------------------------------------------------------------------
;;; Bounded O(1) per-workspace link index (`id:', `roam:', `denote:')
;;; ---------------------------------------------------------------------------

(defun etaf-org--link-files-stamp (files)
  "Compute `(COUNT . MAX-MTIME)' freshness stamp over Org FILES."
  (let ((count 0)
        (max-mt 0.0))
    (dolist (f files)
      (setq count (1+ count))
      (when-let* ((attrs (file-attributes f))
                  (mt (float-time (file-attribute-modification-time attrs))))
        (when (> mt max-mt) (setq max-mt mt))))
    (cons count max-mt)))

(defun etaf-org--parse-roam-aliases (raw)
  "Extract quoted and unquoted alias tokens from `:ROAM_ALIASES:' value RAW."
  (let ((pos 0)
        (len (length raw))
        (out nil))
    (while (< pos len)
      (cond
       ((memq (aref raw pos) '(?\s ?\t)) (setq pos (1+ pos)))
       ((eq (aref raw pos) ?\")
        (let ((end (or (string-search "\"" raw (1+ pos)) len)))
          (let ((tok (string-trim (substring raw (1+ pos) end))))
            (unless (string-empty-p tok) (push tok out)))
          (setq pos (min len (1+ end)))))
       (t
        (let ((end pos))
          (while (and (< end len) (not (memq (aref raw end) '(?\s ?\t))))
            (setq end (1+ end)))
          (let ((tok (string-trim (substring raw pos end))))
            (unless (string-empty-p tok) (push tok out)))
          (setq pos end)))))
    (nreverse out)))

(defun etaf-org--link-index-add-filename (file titles denote)
  "Register FILE's base name and Denote identifier prefix into TITLES/DENOTE."
  (let ((base (downcase (file-name-base file)))
        (ndir (file-name-nondirectory file)))
    (unless (gethash base titles)
      (puthash base file titles))
    (when (string-match "\\`\\([0-9]\\{8\\}T[0-9]\\{6\\}\\)" ndir)
      (puthash (downcase (match-string 1 ndir)) file denote))
    (when (string-match "\\`\\([^-\n]+\\)--" ndir)
      (let ((pfx (downcase (match-string 1 ndir))))
        (unless (gethash pfx denote)
          (puthash pfx file denote))))))

(defun etaf-org--link-index-add-line (file lno text ids titles)
  "Record `:ID:', `#+TITLE:' or `:ROAM_ALIASES:' from TEXT at FILE:LNO."
  (let ((case-fold-search t))
    (cond
     ((string-match "\\`[ \t]*:ID:[ \t]+\\(.+?\\)[ \t]*\\'" text)
      (let ((id (downcase (match-string 1 text))))
        (unless (gethash id ids)
          (puthash id (cons file lno) ids))))
     ((string-match "\\`[ \t]*#\\+TITLE:[ \t]*\\(.+?\\)[ \t]*\\'" text)
      (let ((title (downcase (match-string 1 text))))
        (unless (string-empty-p title)
          (puthash title file titles))))
     ((string-match "\\`[ \t]*:ROAM_ALIASES:[ \t]+\\(.+?\\)[ \t]*\\'" text)
      (dolist (alias (etaf-org--parse-roam-aliases (match-string 1 text)))
        (puthash (downcase alias) file titles))))))

(defun etaf-org--link-index-parse-rg (output root allowed ids titles)
  "Populate IDS and TITLES from `rg -n -H' OUTPUT under ROOT for ALLOWED files."
  (dolist (line (split-string (or output "") "\n" t))
    (when (string-match "\\`\\(.+?\\):\\([0-9]+\\):\\(.*\\)\\'" line)
      (let* ((raw-rel (match-string 1 line))
             (lno (string-to-number (match-string 2 line)))
             (txt (match-string 3 line))
             (rel (string-trim-left raw-rel "\\./"))
             (full (expand-file-name rel root))
             (canon (or (gethash full allowed)
                        (gethash (etaf-org--safe-truename full) allowed))))
        (when canon
          (etaf-org--link-index-add-line canon lno txt ids titles))))))

(defun etaf-org--link-index-store (root stamp files ids titles denote)
  "Store workspace link index entry for ROOT with bounded LRU eviction."
  (when (and (not (gethash root etaf-org--workspace-link-index))
             (>= (hash-table-count etaf-org--workspace-link-index)
                 etaf-org--link-index-max-roots))
    (let ((oldest-k nil)
          (oldest-t most-positive-fixnum))
      (maphash (lambda (k v)
                 (let ((ts (or (plist-get v :built-at) 0.0)))
                   (when (< ts oldest-t)
                     (setq oldest-t ts oldest-k k))))
               etaf-org--workspace-link-index)
      (when oldest-k
        (remhash oldest-k etaf-org--workspace-link-index))))
  (let ((entry (list :built-at (float-time)
                     :stamp stamp
                     :files files
                     :ids ids
                     :titles titles
                     :denote denote)))
    (puthash root entry etaf-org--workspace-link-index)
    entry))

(defun etaf-org--link-index-rg-args (rg)
  "Return single-pass ripgrep command list using RG binary path."
  (list rg "-i" "-n" "-H" "--no-heading" "--color=never"
        "--glob" "*.org"
        "-e" "^[ \t]*:(ID|ROAM_ALIASES):[ \t]+"
        "-e" "^[ \t]*#\\+TITLE:[ \t]*"
        "--" "."))

(defun etaf-org--link-index-allowed-table (files)
  "Build fast lookup table mapping raw and canonical paths of FILES to FILE."
  (let ((allowed (make-hash-table :test #'equal)))
    (dolist (f files)
      (puthash f f allowed)
      (when-let* ((tr (etaf-org--safe-truename f)))
        (puthash tr f allowed)))
    allowed))

(defun etaf-org--build-workspace-link-index (root files stamp)
  "Build and cache workspace link index for ROOT over FILES with STAMP."
  (let ((ids (make-hash-table :test #'equal))
        (titles (make-hash-table :test #'equal))
        (denote (make-hash-table :test #'equal))
        (rg (executable-find "rg")))
    (dolist (f files)
      (etaf-org--link-index-add-filename f titles denote))
    (if (and rg files)
        (let ((allowed (etaf-org--link-index-allowed-table files))
              (default-directory root))
          (with-temp-buffer
            (apply #'call-process (car (etaf-org--link-index-rg-args rg))
                   nil t nil (cdr (etaf-org--link-index-rg-args rg)))
            (etaf-org--link-index-parse-rg
             (buffer-string) root allowed ids titles)))
      (dolist (f files)
        (when (file-readable-p f)
          (with-temp-buffer
            (insert-file-contents f nil 0 etaf-org-assets--max-file-bytes)
            (goto-char (point-min))
            (let ((lno 1))
              (while (not (eobp))
                (etaf-org--link-index-add-line
                 f lno
                 (buffer-substring-no-properties
                  (line-beginning-position) (line-end-position))
                 ids titles)
                (forward-line 1)
                (setq lno (1+ lno))))))))
    (etaf-org--link-index-store root stamp files ids titles denote)))

(defun etaf-org--get-workspace-link-index (session)
  "Return fresh workspace link index plist for SESSION in O(1) when cached."
  (let* ((root (etaf-org-assets--workspace-root session))
         (now (float-time))
         (cached (gethash root etaf-org--workspace-link-index)))
    (if (and cached
             (< (- now (or (plist-get cached :built-at) 0.0))
                etaf-org--link-index-ttl))
        cached
      (let* ((files (etaf-org-assets--collect-org-files root 80))
             (stamp (etaf-org--link-files-stamp files)))
        (if (and cached (equal stamp (plist-get cached :stamp)))
            (progn
              (plist-put cached :built-at now)
              cached)
          (etaf-org--build-workspace-link-index root files stamp))))))

(defun etaf-org--warm-workspace-link-index (session)
  "Asynchronously warm SESSION's workspace link index via `rg' when mounted."
  (when-let* ((etaf-org-allow-local-read)
              ((plist-get session :dir))
              (rg (executable-find "rg"))
              (root (etaf-org-assets--workspace-root session))
              ((not (gethash root etaf-org--workspace-link-warming))))
    (let ((cached (gethash root etaf-org--workspace-link-index)))
      (unless (and cached
                   (< (- (float-time) (or (plist-get cached :built-at) 0.0))
                      etaf-org--link-index-ttl))
        (puthash root t etaf-org--workspace-link-warming)
        (let* ((files (etaf-org-assets--collect-org-files root 80))
               (stamp (etaf-org--link-files-stamp files))
               (allowed (etaf-org--link-index-allowed-table files))
               (job nil))
          (if (null files)
              (progn
                (remhash root etaf-org--workspace-link-warming)
                (etaf-org--link-index-store
                 root stamp nil
                 (make-hash-table :test #'equal)
                 (make-hash-table :test #'equal)
                 (make-hash-table :test #'equal)))
            (setq job
                  (etaf-process-run
                   (etaf-org--link-index-rg-args rg)
                   :name "etaf-org-link-index"
                   :directory root
                   :timeout 10
                   :callback
                   (lambda (res)
                     (remhash root etaf-org--workspace-link-warming)
                     (etaf-org-assets--untrack-job session job)
                     (when (eq (plist-get res :status) 'exit)
                       (let ((ids (make-hash-table :test #'equal))
                             (titles (make-hash-table :test #'equal))
                             (denote (make-hash-table :test #'equal)))
                         (dolist (f files)
                           (etaf-org--link-index-add-filename f titles denote))
                         (etaf-org--link-index-parse-rg
                          (plist-get res :output) root allowed ids titles)
                         (etaf-org--link-index-store
                          root stamp files ids titles denote))))))
            (etaf-org-assets--track-job session job)))))))

(defun etaf-org--scan-workspace-id (session id)
  "Look up `:ID: ID' across SESSION's workspace `.org' index in O(1)."
  (when (and etaf-org-allow-local-read (plist-get session :dir)
             (stringp id) (not (string-empty-p id)))
    (let* ((index (etaf-org--get-workspace-link-index session))
           (hit (gethash (downcase (string-trim id)) (plist-get index :ids))))
      (when hit
        (cons 'file hit)))))

(defun etaf-org--find-id-in-workspace (session id)
  "Search SESSION's current document, workspace index and `org-id' for ID."
  (let* ((doc (etaf-org--read session :document))
         (file-id (cdr (assoc-string "ID" (plist-get doc :file-properties) t)))
         (local (if (and file-id (string-equal-ignore-case file-id id))
                    'top
                  (cl-block found
                    (etaf-org--walk-sections
                     (plist-get doc :sections)
                     (lambda (sec)
                       (when-let* ((sid (cdr (assoc-string
                                              "ID"
                                              (etaf-org-section-properties sec)
                                              t))))
                         (when (string-equal-ignore-case sid id)
                           (cl-return-from found (etaf-org-section-id sec))))))))))
    (cond
     ((eq local 'top) (cons 'top nil))
     (local (cons 'local local))
     (t
      (or (etaf-org--scan-workspace-id session id)
          (when (fboundp 'org-id-find)
            (when-let* ((hit (condition-case err
                                 (org-id-find id)
                               (error
                                (message "etaf-org: org-id-find %s failed: %s"
                                         id (error-message-string err))
                                nil))))
              (cons 'file-pos hit))))))))

(defun etaf-org--find-roam-or-denote (session kind target)
  "Locate workspace Org file matching `roam:' title/alias or `denote:' ID in O(1)."
  (when etaf-org-allow-local-read
    (let* ((key (string-trim (if (eq kind 'roam)
                                 (substring target 5)
                               (substring target 7))))
           (lkey (downcase key))
           (index (etaf-org--get-workspace-link-index session)))
      (if (eq kind 'denote)
          (or (gethash lkey (plist-get index :denote))
              (cl-find-if (lambda (f)
                            (string-prefix-p lkey
                                             (downcase (file-name-nondirectory f))))
                          (plist-get index :files)))
        (gethash lkey (plist-get index :titles))))))

;;; ---------------------------------------------------------------------------
;;; Target activation, footnotes & peek dialog
;;; ---------------------------------------------------------------------------

(defun etaf-org--open-file-search (session path search)
  "Open PATH and jump to optional SEARCH (`#id', `*Heading', line or text)."
  (cond
   ((and (string-match-p "\\.org\\'" path) (file-readable-p path))
    (if (and search
             (let ((p-true (etaf-org--safe-truename path))
                   (s-true (etaf-org--safe-truename (plist-get session :file))))
               (and p-true s-true (equal p-true s-true))))
        (cond
         ((string-match-p "\\`[0-9]+\\'" search)
          (when-let* ((pos (etaf-org--position-for-source-line
                            session (string-to-number search)))
                      (buf (etaf-org--buffer session)))
            (with-current-buffer buf (goto-char pos))))
         ((or (string-prefix-p "#" search) (string-prefix-p "*" search))
          (etaf-org--open-target session search))
         (t
          (or (etaf-org--jump-target session search)
              (etaf-org--open-target session (concat "*" search)))))
      (if-let* ((open-fn (plist-get session :open-file)))
          (let ((buf (funcall open-fn path)))
            (when (and search (buffer-live-p buf))
              (with-current-buffer buf
                (when-let* ((s (etaf-app-state buf)))
                  (etaf-org--open-file-search s path search)))))
        (find-file-other-window path))))
   (t
    (let ((buf (find-file-other-window path)))
      (when (and search (buffer-live-p buf))
        (with-current-buffer buf
          (goto-char (point-min))
          (if (string-match-p "\\`[0-9]+\\'" search)
              (forward-line (max 0 (1- (string-to-number search))))
            (search-forward search nil t))))))))

(defun etaf-org--open-id-target (session target)
  "Follow `id:' link TARGET in SESSION."
  (let* ((uid (substring target 3))
         (hit (etaf-org--find-id-in-workspace session uid)))
    (pcase (car hit)
      ('top
       (when-let* ((buf (etaf-org--buffer session)))
         (with-current-buffer buf (goto-char (point-min)))))
      ('local
       (etaf-org--reveal (cdr hit) session)
       (etaf-org--flush session)
       (etaf-org--locate-id session (cdr hit)))
      ('file
       (let ((fpath (car (cdr hit)))
             (lno (cdr (cdr hit))))
         (etaf-org--open-file-search
          session fpath (and lno (number-to-string lno)))))
      ('file-pos
       (let ((buf (find-file-other-window (car (cdr hit)))))
         (when (and (buffer-live-p buf) (integerp (cdr (cdr hit))))
           (with-current-buffer buf
             (goto-char (min (point-max) (cdr (cdr hit))))))))
      (_ (message "Unknown Org id: %s" target)))))

(defun etaf-org--open-file-or-fuzzy-target (session kind target)
  "Follow `file', `fuzzy', `other' or `attachment' link TARGET in SESSION."
  (let* ((raw (if (string-prefix-p "file:" target) (substring target 5) target))
         (parts (split-string raw "::"))
         (path (etaf-org--link-file target (plist-get session :dir)))
         (search (cadr parts)))
    (cond
     ((and (memq kind '(other fuzzy)) (not (and path (file-exists-p path))))
      (cond
       ((etaf-org--jump-target session target) t)
       ((when-let* ((id (etaf-org--section-by-title session target)))
          (etaf-org--reveal id session)
          (etaf-org--flush session)
          (etaf-org--locate-id session id)))
       (t (message "Target not found: %s" target))))
     ((and path (string-match-p "\\.org\\'" path) (file-readable-p path))
      (etaf-org--open-file-search session path search))
     ((and path (file-exists-p path)
           (member (downcase (or (file-name-extension path) ""))
                   etaf-org--image-extensions))
      (etaf-org--activate-media session 'image path))
     ((and path (file-exists-p path)
           (member (downcase (or (file-name-extension path) ""))
                   etaf-org--audio-extensions))
      (etaf-org--activate-media session 'audio path))
     ((and path (file-exists-p path) (etaf-org--video-or-file-p path))
      (etaf-org--activate-media session 'video path))
     ((and path (file-exists-p path))
      (etaf-org--open-file-search session path search))
     ((and path (etaf-org--remote-url-p path))
      (browse-url path))
     (t (message "Target not found: %s" target)))))

(defun etaf-org--open-target (session target)
  "Act on link TARGET in SESSION."
  (let ((cb (plist-get session :on-link)))
    (unless (and (functionp cb) (funcall cb target))
      (let ((kind (etaf-org--link-kind target)))
        (pcase kind
          ((or 'url 'mail) (etaf-org--open-url target))
          ('doi
           (etaf-org--open-url
            (concat "https://doi.org/" (string-trim (substring target 4)))))
          ('headline
           (let ((title (string-trim (substring target 1))))
             (if-let* ((id (etaf-org--section-by-title session title)))
                 (progn (etaf-org--reveal id session)
                        (etaf-org--flush session)
                        (etaf-org--locate-id session id))
               (message "No heading named %s" title))))
          ('custom-id
           (let ((id (substring target 1)))
             (if (etaf-org--fold-cell session id)
                 (progn (etaf-org--reveal id session)
                        (etaf-org--flush session)
                        (etaf-org--locate-id session id))
               (message "No section with CUSTOM_ID %s" id))))
          ('id (etaf-org--open-id-target session target))
          ((or 'roam 'denote)
           (if-let* ((found (etaf-org--find-roam-or-denote session kind target)))
               (if-let* ((open-fn (plist-get session :open-file)))
                   (funcall open-fn found)
                 (find-file-other-window found))
             (if-let* ((local-id (and (eq kind 'roam)
                                      (etaf-org--section-by-title
                                       session (substring target 5)))))
                 (progn (etaf-org--reveal local-id session)
                        (etaf-org--flush session)
                        (etaf-org--locate-id session local-id))
               (message "Target not found: %s" target))))
          ('info
           (let ((node (substring target 5)))
             (if (fboundp 'info) (info node) (message "info: %s" node))))
          ('help
           (let ((sym (intern-soft (substring target 5))))
             (if sym (describe-symbol sym) (message "Unknown symbol: %s" target))))
          ((or 'file 'other 'fuzzy 'attachment)
           (etaf-org--open-file-or-fuzzy-target session kind target))
          (_ (message "This link type cannot be activated: %s" target)))))))

(defun etaf-org--jump-footnote (session label)
  "Move point to footnote LABEL in SESSION's buffer, saving return position."
  (let* ((document (etaf-org--read session :document))
         (entry (cl-find label (plist-get document :footnotes)
                         :key (lambda (footnote) (plist-get footnote :label))
                         :test #'equal))
         (buffer (etaf-org--buffer session))
         (runtime (etaf-org--runtime session))
         (ref (etaf-org--footnote-ref label)))
    (if (and entry (buffer-live-p buffer))
        (with-current-buffer buffer
          (plist-put session :footnote-return (point))
          (push-mark (point) t)
          (let ((pos (and (etaf-host-ref-live-p runtime ref)
                          (etaf-host-ref-position runtime ref))))
            (if pos
                (progn
                  (goto-char pos)
                  (beginning-of-line))
              (goto-char (point-max))
              (when (search-backward (format "[%d]" (plist-get entry :number)) nil t)
                (beginning-of-line)))
            (when-let* ((window (get-buffer-window buffer t)))
              (set-window-point window (point))
              (with-selected-window window (recenter 0)))))
      (message "Footnote %s not found" label))))

(defun etaf-org--return-from-footnote (session _label)
  "Jump back to the reference point saved before visiting a footnote."
  (let ((pos (plist-get session :footnote-return))
        (buffer (etaf-org--buffer session)))
    (when (and (integerp pos) (buffer-live-p buffer))
      (with-current-buffer buffer
        (goto-char (min pos (point-max)))
        (when-let* ((window (get-buffer-window buffer t)))
          (with-selected-window window (recenter)))))))

(defun etaf-org--jump-target (session name)
  "Move point to SESSION's target NAME (`<<target>>' or `#+NAME:') and recenter."
  (let* ((document (etaf-org--read session :document))
         (targets (plist-get document :targets))
         (section (and (hash-table-p targets) (gethash name targets)))
         (id (and section (etaf-org-section-id section))))
    (when id
      (etaf-org--reveal id session)
      (etaf-org--flush session)
      (etaf-org--locate-id session id))))

(defun etaf-org--peek-citation (session key)
  "Show in-buffer peek card for citation KEY in SESSION."
  (let* ((bib (plist-get session :bibliography))
         (entry (and (hash-table-p bib) (gethash key bib)))
         (body (if entry
                   (string-join
                    (delq nil
                          (list (when-let* ((t0 (plist-get entry :title)))
                                  (format "标题：%s" t0))
                                (when-let* ((a0 (plist-get entry :author)))
                                  (format "作者：%s" a0))
                                (when-let* ((y0 (plist-get entry :year)))
                                  (format "年份：%s" y0))
                                (when-let* ((d0 (plist-get entry :doi)))
                                  (format "DOI：%s" d0))))
                    "\n")
                 (format "引用键 @%s（未在本地参考文献库中找到条目）" key))))
    (etaf-org--write session :peek
                     (list :key (concat "cite:" key)
                           :kind "参考文献" :title (concat "@" key) :body body))))

(defun etaf-org--peek-symbol (session name)
  "Show in-buffer peek card for Emacs symbol NAME in SESSION."
  (let* ((data (etaf-org-assets-compute-symbol (list :name name)))
         (body (if (plist-get data :ok)
                   (concat (format "类型：%s" (plist-get data :kind))
                           (when (plist-get data :signature)
                             (format "\n签名：%s" (plist-get data :signature)))
                           (when (plist-get data :doc)
                             (format "\n\n%s" (plist-get data :doc))))
                 (or (plist-get data :error) (format "未找到符号：%s" name)))))
    (etaf-org--write session :peek
                     (list :key (concat "sym:" name)
                           :kind "符号" :title name :body body
                           :target (concat "help:" name)))))

(defun etaf-org--section-excerpt (sec &optional max-chars)
  "Return a plain-text excerpt of SECTION's body capped at MAX-CHARS."
  (let ((cap (or max-chars 380))
        (parts nil))
    (dolist (b (etaf-org-section-body sec))
      (let ((txt (cond
                  ((plist-get b :inlines)
                   (etaf-org-inline-plain-text (plist-get b :inlines)))
                  ((stringp (plist-get b :text))
                   (plist-get b :text))
                  (t nil))))
        (when (and (stringp txt) (not (string-blank-p txt)))
          (push (string-trim txt) parts))))
    (let ((joined (string-join (nreverse parts) "\n\n")))
      (if (> (length joined) cap)
          (concat (substring joined 0 cap) "…")
        joined))))

(defun etaf-org--peek-target-at-point (session)
  "Return the nearest link/footnote/citation target string at point in SESSION."
  (let ((buffer (etaf-org--buffer session))
        (runtime (etaf-org--runtime session))
        (target nil))
    (when (and (buffer-live-p buffer) runtime)
      (with-current-buffer buffer
        (let ((pt (point))
              (lbol (line-beginning-position))
              (leol (line-end-position))
              (best-dist most-positive-fixnum))
          (dolist (entry (etaf-runtime-host-props-entries runtime))
            (when-let* ((attrs (plist-get (cdr entry) :attributes))
                        (dt (cdr (assq 'target attrs)))
                        ((etaf-host-ref-live-p runtime (car entry)))
                        (pos (etaf-host-ref-position runtime (car entry))))
              (when (and (>= pos lbol) (<= pos leol) (<= pos pt))
                (let ((dist (- pt pos)))
                  (when (and (<= dist 48) (< dist best-dist))
                    (setq best-dist dist target dt)))))))))
    target))

(defun etaf-org--peek-footnote (session target label)
  "Publish floating peek card for footnote LABEL (TARGET) in SESSION."
  (let* ((doc (etaf-org--read session :document))
         (fn (cl-find label (plist-get doc :footnotes)
                      :key (lambda (f) (plist-get f :label)) :test #'equal))
         (txt (cond
               ((plist-get fn :inlines)
                (etaf-org-inline-plain-text (plist-get fn :inlines)))
               ((plist-get fn :blocks)
                (mapconcat (lambda (b)
                             (or (and (plist-get b :inlines)
                                      (etaf-org-inline-plain-text
                                       (plist-get b :inlines)))
                                 (plist-get b :text) ""))
                           (plist-get fn :blocks) "\n\n"))
               (t "（无定义）"))))
    (etaf-org--write session :peek
                     (list :key target :kind "脚注"
                           :title (format "[%s]" label) :body txt))))

(defun etaf-org--peek-section-for-link (session kind target)
  "Return matching local section for link KIND and TARGET in SESSION, or nil."
  (pcase kind
    ('headline
     (when-let* ((id (etaf-org--section-by-title session (substring target 1))))
       (etaf-org--section-by-id session id)))
    ('custom-id
     (etaf-org--section-by-id session (substring target 1)))
    ('id
     (let ((hit (etaf-org--find-id-in-workspace session (substring target 3))))
       (when (eq (car hit) 'local)
         (etaf-org--section-by-id session (cdr hit)))))
    ((or 'other 'fuzzy)
     (or (when-let* ((id (etaf-org--section-by-title session target)))
           (etaf-org--section-by-id session id))
         (let ((doc (etaf-org--read session :document)))
           (and (hash-table-p (plist-get doc :targets))
                (gethash target (plist-get doc :targets))))))
    (_ nil)))

(defun etaf-org--peek-file-excerpt (session kind target)
  "Return first 12 lines of local file TARGET for KIND in SESSION, or nil."
  (when (and etaf-org-allow-local-read (memq kind '(file other fuzzy attachment)))
    (let* ((raw (if (string-prefix-p "file:" target) (substring target 5) target))
           (file-part (car (split-string raw "::")))
           (safe (etaf-org-assets--safe-path session file-part)))
      (when (and safe (file-readable-p safe) (not (file-directory-p safe)))
        (with-temp-buffer
          (insert-file-contents safe nil 0 1200)
          (let* ((lines (split-string (buffer-string) "\n"))
                 (head (seq-take lines (min 12 (length lines)))))
            (concat (string-join head "\n")
                    (when (> (length lines) 12) "\n…"))))))))

(defun etaf-org--peek-link-target (session target)
  "Publish floating peek card for general link TARGET in SESSION."
  (let* ((kind (etaf-org--link-kind target))
         (sec (etaf-org--peek-section-for-link session kind target))
         (file-excerpt (unless sec
                         (etaf-org--peek-file-excerpt session kind target)))
         (body (cond
                (sec
                 (let ((ex (etaf-org--section-excerpt sec 360)))
                   (concat (format "章节：%s" (etaf-org-section-title-plain sec))
                           (if (string-empty-p ex) "" (concat "\n\n" ex)))))
                (file-excerpt file-excerpt)
                ((eq kind 'url) (format "外部链接：%s" target))
                ((eq kind 'doi)
                 (format "DOI：https://doi.org/%s" (substring target 4)))
                ((eq kind 'headline)
                 (format "文档标题跳转：%s" (substring target 1)))
                ((eq kind 'custom-id)
                 (format "CUSTOM_ID 锚点：%s" (substring target 1)))
                (t (format "链接目标：%s" target)))))
    (etaf-org--write session :peek
                     (list :key target :kind (if sec "章节速览" "链接")
                           :title (if sec (etaf-org-section-title-plain sec) target)
                           :body body :target target))))

(defun etaf-org--peek-at-point (session)
  "Open or toggle floating peek dialog for link/footnote/citation at point."
  (let ((current (etaf-org--read session :peek))
        (target (etaf-org--peek-target-at-point session)))
    (cond
     ((and target current (equal (plist-get current :key) target))
      (etaf-org--write session :peek nil))
     ((null target)
      (if current
          (etaf-org--write session :peek nil)
        (message "光标处没有可速览的链接、脚注或引用")))
     ((string-prefix-p "cite:" target)
      (etaf-org--peek-citation session (substring target 5)))
     ((string-prefix-p "sym:" target)
      (etaf-org--peek-symbol session (substring target 4)))
     ((string-prefix-p "fn:" target)
      (etaf-org--peek-footnote session target (substring target 3)))
     ((string-prefix-p "target:" target)
      (let* ((name (substring target 7))
             (doc (etaf-org--read session :document))
             (sec (and (hash-table-p (plist-get doc :targets))
                       (gethash name (plist-get doc :targets)))))
        (etaf-org--write
         session :peek
         (list :key target :kind "目标" :title name
               :body (if sec
                         (concat (format "位于章节：%s"
                                         (etaf-org-section-title-plain sec))
                                 (let ((ex (etaf-org--section-excerpt sec 280)))
                                   (if (string-empty-p ex) "" (concat "\n\n" ex))))
                       "文档内锚点")
               :target name))))
     (t (etaf-org--peek-link-target session target)))))

(provide 'etaf-org-model-links)
;;; etaf-org-model-links.el ends here
