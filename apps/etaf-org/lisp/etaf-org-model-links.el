;;; etaf-org-model-links.el --- Link targets, media lightbox, workspace ID search and peek dialog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal session model module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-shell)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-model-nav)
(require 'etaf-org-model-media)

(declare-function org-id-find "org-id" (id &optional markerp))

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

(defun etaf-org--video-or-file-p (path)
  "Return non-nil when PATH is a binary media/PDF file."
  (member (downcase (or (file-name-extension path) ""))
          (append etaf-org--video-extensions etaf-org--image-extensions '("pdf"))))

(defun etaf-org--gallery-video-playable-p ()
  "Return non-nil when `etaf-media-viewer' can decode videos."
  (or (and (fboundp 'etaf-video-available-p) (etaf-video-available-p))
      (and (executable-find "ffmpeg") t)))

(defun etaf-org--video-handle (session key)
  "Return a stable video player handle symbol for KEY in SESSION."
  (let ((table (plist-get session :video-handles)))
    (or (and (hash-table-p table) (gethash key table))
        (let ((sym (make-symbol "etaf-org-video")))
          (when (hash-table-p table) (puthash key sym table))
          sym))))

(defun etaf-org--collect-gallery-media (session)
  "Return gallery items `(:kind :src :caption :source-size :loop)' in SESSION."
  (let ((video-ok (etaf-org--gallery-video-playable-p))
        (items nil)
        (seen (make-hash-table :test #'equal)))
    (cl-labels
        ((add (media &optional caption)
           (when-let* ((path (plist-get media :path))
                       (kind (or (plist-get media :kind) 'image))
                       (ready (pcase kind
                                ('video (and video-ok
                                             (or (plist-get media :exists)
                                                 (etaf-doc-cache-http-url-p path))))
                                (_ (plist-get media :exists)))))
             (unless (gethash path seen)
               (puthash path t seen)
               (let ((size (when (and (plist-get media :width)
                                      (plist-get media :height))
                             (cons (plist-get media :width)
                                   (plist-get media :height)))))
                 (push (append
                        (list :kind kind
                              :src path
                              :caption (or (and (stringp caption)
                                                (not (string-empty-p caption))
                                                caption)
                                           (plist-get media :alt)
                                           (if (etaf-doc-cache-http-url-p path)
                                               path
                                             (file-name-nondirectory path))))
                        (when size (list :source-size size))
                        (when (eq kind 'animation) (list :loop t)))
                       items))))))
      (etaf-org--walk-published-blocks
       (etaf-org--read session :document)
       (lambda (block)
         (when-let* ((media (plist-get block :media)))
           (add media (plist-get block :caption)))
         (when-let* ((ic-media (plist-get block :image-card-media)))
           (add ic-media (or (plist-get (plist-get block :attrs) :title)
                             (plist-get (plist-get block :attrs) :caption))))
         (when (eq (plist-get block :type) 'table)
           (dolist (row (plist-get block :rows))
             (dolist (cell (plist-get row :cells))
               (dolist (node (plist-get cell :inlines))
                 (when-let* ((media (plist-get node :media)))
                   (add media (plist-get media :alt)))))))
         (when-let* ((pic (plist-get block :picture)))
           (unless (gethash pic seen)
             (puthash pic t seen)
             (let ((px (plist-get block :picture-pixels)))
               (push (append
                      (list :kind 'image
                            :src pic
                            :caption (or (plist-get block :caption)
                                         (file-name-nondirectory pic)))
                      (when px (list :source-size px)))
                     items)))))))
    (nreverse items)))

(defun etaf-org--open-lightbox (session path &optional caption kind loop-p start-position)
  "Open SESSION's floating `etaf-media-viewer' at media PATH.
Supports `image', `animation', `audio' and playable local or remote `video'.
Optional START-POSITION seconds resumes video/audio playback seamlessly.
Clears any active inline video before launching the floating viewer."
  (let* ((buf (plist-get session :buffer))
         (win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (frame (and (window-live-p win) (window-frame win)))
         (use-lb (pcase etaf-org-media-lightbox
                   ('t t)
                   ('auto (plist-get (etaf-display-capabilities frame) :pixels))
                   (_ nil)))
         (probe (and (stringp path) (etaf-media-probe path :kind kind)))
         (eff-kind (or kind (and probe (plist-get probe :kind)) 'image))
         (can-open (and use-lb (buffer-live-p buf) (stringp path)
                        (pcase eff-kind
                          ('video (and (etaf-org--gallery-video-playable-p)
                                       (or (file-readable-p path)
                                           (etaf-doc-cache-http-url-p path))))
                          ('audio (or (file-readable-p path)
                                      (etaf-doc-cache-http-url-p path)))
                          (_ (file-readable-p path))))))
    (when can-open
      (when-let* ((vref (etaf-org--ref session :video-active)))
        (when (etaf-value vref) (etaf-set-value vref nil)))
      (let* ((items (etaf-org--collect-gallery-media session))
             (size (when (and probe (plist-get probe :width) (plist-get probe :height))
                     (cons (plist-get probe :width) (plist-get probe :height))))
             (dur (and probe (plist-get probe :duration)))
             (idx (or (cl-position path items
                                   :key (lambda (it) (plist-get it :src))
                                   :test #'equal)
                      (progn
                        (setq items
                              (append items
                                      (list (append
                                             (list :kind eff-kind
                                                   :src path
                                                   :caption (or caption
                                                                (if (etaf-doc-cache-http-url-p path)
                                                                    path
                                                                  (file-name-nondirectory path))))
                                             (when size (list :source-size size))
                                             (when dur (list :duration dur))
                                             (when (or loop-p (eq eff-kind 'animation))
                                               (list :loop t))))))
                        (1- (length items))))))
        (etaf-org--write session :lightbox
                         (append (list :items items :index idx)
                                 (when (and (numberp start-position) (> start-position 0))
                                   (list :start-position (float start-position)))))
        t))))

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

(defun etaf-org--scan-workspace-id (session id)
  "Search workspace `.org' files of SESSION for `:ID: ID' property."
  (when (and etaf-org-allow-local-read (plist-get session :dir))
    (let* ((root (etaf-org-assets--workspace-root session))
           (needle (format ":ID:[ \t]+%s[ \t]*$" (regexp-quote id))))
      (cl-block ws
        (dolist (f (etaf-org-assets--collect-org-files root 60))
          (when (file-readable-p f)
            (with-temp-buffer
              (insert-file-contents f nil 0 etaf-org-assets--max-file-bytes)
              (goto-char (point-min))
              (let ((case-fold-search t))
                (when (re-search-forward needle nil t)
                  (cl-return-from ws (cons 'file (cons f (line-number-at-pos)))))))))))))

(defun etaf-org--find-id-in-workspace (session id)
  "Search SESSION's current document, workspace `.org' files and `org-id' for ID."
  (let* ((doc (etaf-org--read session :document))
         (file-id (cdr (assoc-string "ID" (plist-get doc :file-properties) t)))
         (local (if (equal file-id id)
                    'top
                  (cl-block found
                    (etaf-org--walk-sections
                     (plist-get doc :sections)
                     (lambda (sec)
                       (when (equal (cdr (assoc-string "ID" (etaf-org-section-properties sec) t)) id)
                         (cl-return-from found (etaf-org-section-id sec)))))))))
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
  "Locate workspace Org file matching `roam:' title/alias or `denote:' ID."
  (when etaf-org-allow-local-read
    (let* ((root (etaf-org-assets--workspace-root session))
           (key (string-trim (if (eq kind 'roam) (substring target 5) (substring target 7))))
           (lkey (downcase key))
           (files (etaf-org-assets--collect-org-files root 80)))
      (if (eq kind 'denote)
          (cl-find-if (lambda (f) (string-prefix-p key (file-name-nondirectory f))) files)
        (or (cl-find-if (lambda (f) (equal (downcase (file-name-base f)) lkey)) files)
            (cl-block roam-hit
              (dolist (f files)
                (when (file-readable-p f)
                  (with-temp-buffer
                    (insert-file-contents f nil 0 4096)
                    (goto-char (point-min))
                    (let ((case-fold-search t))
                      (when (or (re-search-forward
                                 (format "^#\\+TITLE:[ \t]*%s[ \t]*$" (regexp-quote key)) nil t)
                                (re-search-forward
                                 (format ":ROAM_ALIASES:.*%s" (regexp-quote key)) nil t))
                        (cl-return-from roam-hit f))))))))))))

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
          (when-let* ((pos (etaf-org--position-for-source-line session (string-to-number search)))
                      (buf (etaf-org--buffer session)))
            (with-current-buffer buf (goto-char pos))))
         ((string-prefix-p "#" search)
          (etaf-org--open-target session search))
         ((string-prefix-p "*" search)
          (etaf-org--open-target session search))
         (t
          (or (etaf-org--jump-target session search)
              (etaf-org--open-target session (concat "*" search)))))
      (if (functionp etaf-org--open-file-fn)
          (let ((buf (funcall etaf-org--open-file-fn path)))
            (when (and search (buffer-live-p buf))
              (with-current-buffer buf
                (when-let* ((s (etaf-app-state buf)))
                  (etaf-org--open-file-search s path search)))))
        (find-file-other-window path))))
   (t
    (let ((buf (find-file-other-window path)))
      (when (and search (buffer-live-p buf))
        (with-current-buffer buf
          (cond
           ((string-match-p "\\`[0-9]+\\'" search)
            (goto-char (point-min))
            (forward-line (max 0 (1- (string-to-number search)))))
           (t
            (goto-char (point-min))
            (search-forward search nil t)))))))))

(defun etaf-org--open-target (session target)
  "Act on link TARGET in SESSION."
  (let ((cb (plist-get session :on-link)))
    (unless (and (functionp cb) (funcall cb target))
      (let* ((kind (etaf-org--link-kind target))
             (dir (plist-get session :dir)))
        (pcase kind
          ((or 'url 'mail) (etaf-org--open-url target))
          ('doi
           (let ((doi (string-trim (substring target 4))))
             (etaf-org--open-url (concat "https://doi.org/" doi))))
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
          ('id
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
                  (etaf-org--open-file-search session fpath (and lno (number-to-string lno)))))
               ('file-pos
                (let ((buf (find-file-other-window (car (cdr hit)))))
                  (when (and (buffer-live-p buf) (integerp (cdr (cdr hit))))
                    (with-current-buffer buf
                      (goto-char (min (point-max) (cdr (cdr hit))))))))
               (_ (message "Unknown Org id: %s" target)))))
          ((or 'roam 'denote)
           (if-let* ((found (etaf-org--find-roam-or-denote session kind target)))
               (if (functionp etaf-org--open-file-fn)
                   (funcall etaf-org--open-file-fn found)
                 (find-file-other-window found))
             (if-let* ((local-id (and (eq kind 'roam)
                                      (etaf-org--section-by-title session (substring target 5)))))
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
           (let* ((raw (if (string-prefix-p "file:" target) (substring target 5) target))
                  (parts (split-string raw "::"))
                  (path (etaf-org--link-file target dir))
                  (search (cadr parts)))
             (cond
              ;; Fuzzy in-document target (`<<target>>', `#+NAME:', or heading title).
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
          (let ((pos (and runtime ref (etaf-host-ref-position runtime ref))))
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
                          (list (when-let* ((t0 (plist-get entry :title))) (format "标题：%s" t0))
                                (when-let* ((a0 (plist-get entry :author))) (format "作者：%s" a0))
                                (when-let* ((y0 (plist-get entry :year))) (format "年份：%s" y0))
                                (when-let* ((d0 (plist-get entry :doi))) (format "DOI：%s" d0))))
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
                                      (etaf-org-inline-plain-text (plist-get b :inlines)))
                                 (plist-get b :text) ""))
                           (plist-get fn :blocks) "\n\n"))
               (t "（无定义）"))))
    (etaf-org--write session :peek
                     (list :key target :kind "脚注" :title (format "[%s]" label) :body txt))))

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
         (file-excerpt (unless sec (etaf-org--peek-file-excerpt session kind target)))
         (body (cond
                (sec
                 (let ((ex (etaf-org--section-excerpt sec 360)))
                   (concat (format "章节：%s" (etaf-org-section-title-plain sec))
                           (if (string-empty-p ex) "" (concat "\n\n" ex)))))
                (file-excerpt file-excerpt)
                ((eq kind 'url) (format "外部链接：%s" target))
                ((eq kind 'doi) (format "DOI：https://doi.org/%s" (substring target 4)))
                ((eq kind 'headline) (format "文档标题跳转：%s" (substring target 1)))
                ((eq kind 'custom-id) (format "CUSTOM_ID 锚点：%s" (substring target 1)))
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
        (etaf-org--write session :peek
                         (list :key target :kind "目标" :title name
                               :body (if sec
                                         (concat (format "位于章节：%s" (etaf-org-section-title-plain sec))
                                                 (let ((ex (etaf-org--section-excerpt sec 280)))
                                                   (if (string-empty-p ex) "" (concat "\n\n" ex))))
                                       "文档内锚点")
                               :target name))))
     (t (etaf-org--peek-link-target session target)))))

;;; ---------------------------------------------------------------------------
;;; Rendering environment
;;; ---------------------------------------------------------------------------

(setq etaf-org--activate-media-fn #'etaf-org--activate-media)

(provide 'etaf-org-model-links)
;;; etaf-org-model-links.el ends here
