;;; etaf-org-model-media.el --- Source reading, parsing and publish-time media/asset attachment -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Internal session model module for `etaf-org'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-doc)
(require 'etaf-org-cache)
(require 'etaf-org-node)
(require 'etaf-org-parse)
(require 'etaf-org-derive)
(require 'etaf-org-state)
(require 'etaf-org-assets)
(require 'etaf-org-typeset)
(require 'etaf-org-qrcode)

(defun etaf-org--remote-url-p (target)
  "Return non-nil when TARGET is a remote resource."
  (and (stringp target)
       (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" target)))

(defun etaf-org--read-source (file)
  "Return FILE's text, signaling `etaf-org-error' on failure."
  (unless (file-readable-p file)
    (signal 'etaf-org-error (list (format "Cannot read file: %s" file))))
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

(defun etaf-org--parse-text (text session &optional live-p)
  "Parse TEXT for SESSION (with optional LIVE-P provisional block closing)."
  (condition-case err
      (let* ((setup-lines (etaf-org-assets-collect-setupfiles session text))
             (doc (etaf-org--parse text
                                   :file (plist-get session :file)
                                   :flavor (plist-get session :flavor)
                                   :setup-lines setup-lines
                                   :live-p live-p)))
        (setq doc (etaf-org-derive doc (plist-get session :today)))
        (let ((bib (etaf-org-assets-load-bibliographies session doc)))
          (plist-put doc :bibliography bib)))
    (etaf-org-error (signal 'etaf-org-error (cdr err)))
    (error (signal 'etaf-org-error (cdr err)))))

;;; ---------------------------------------------------------------------------
;;; Media resolution (publish-time, zero network I/O in headless)
;;; ---------------------------------------------------------------------------

(defun etaf-org--link-file (target dir)
  "Return TARGET as an absolute file name relative to DIR, or nil."
  (let* ((raw (if (string-prefix-p "file:" target)
                  (substring target 5)
                target))
         (path (car (split-string raw "::")))
         (path (if (string-prefix-p "attachment:" (or path ""))
                   (substring path 11)
                 path)))
    (when (and path (not (string-empty-p path))
               (not (etaf-org--remote-url-p path)))
      (expand-file-name path (or dir default-directory)))))

(defun etaf-org--lone-link (block)
  "Return the single link of a paragraph BLOCK, or nil."
  (when (eq (plist-get block :type) 'paragraph)
    (let ((inlines (cl-remove-if
                    (lambda (node)
                      (and (eq (plist-get node :type) 'text)
                           (string-blank-p (or (plist-get node :text) ""))))
                    (plist-get block :inlines))))
      (and (= 1 (length inlines))
           (eq (plist-get (car inlines) :type) 'link)
           (car inlines)))))

(defun etaf-org--resolve-image-link (link session &optional allow-extensionless)
  "Return a `:media' image/animation descriptor for Org LINK in SESSION, or nil."
  (let ((kind (plist-get link :kind))
        (target (plist-get link :target))
        (desc (plist-get link :desc)))
    (cond
     ((memq kind '(file other fuzzy attachment))
      (let* ((path (etaf-org--link-file target (plist-get session :dir)))
             (ext (and path (downcase (or (file-name-extension path) ""))))
             (image (member ext etaf-org--image-extensions))
             (probe (and image path (etaf-media-probe path)))
             (exists (and probe (plist-get probe :exists))))
        (when image
          (list :path path
                :kind (or (and probe (plist-get probe :kind)) 'image)
                :exists exists
                :width (and probe (plist-get probe :width))
                :height (and probe (plist-get probe :height))
                :playable (and probe (plist-get probe :playable))
                :alt (when desc (etaf-org-inline-plain-text desc))))))
     ((and (eq kind 'url)
           target
           (etaf-org-cache--image-url-p target allow-extensionless))
      (let* ((cached (etaf-org-cache-image-path target))
             (probe (and cached (etaf-media-probe cached)))
             (exists (and probe (plist-get probe :exists))))
        (list :path (or cached target)
              :remote-url target
              :kind (or (and probe (plist-get probe :kind)) 'image)
              :exists exists
              :width (and probe (plist-get probe :width))
              :height (and probe (plist-get probe :height))
              :playable (and probe (plist-get probe :playable))
              :alt (when desc (etaf-org-inline-plain-text desc))))))))

(defun etaf-org--resolve-inline-media (inlines session)
  "Attach `:media' descriptors onto bare image links inside INLINES."
  (let ((changed nil))
    (let ((mapped
           (mapcar
            (lambda (node)
              (cond
               ((and (eq (plist-get node :type) 'link)
                     (null (plist-get node :desc)))
                (if-let* ((media (etaf-org--resolve-image-link node session)))
                    (if (equal media (plist-get node :media))
                        node
                      (setq changed t)
                      (plist-put (copy-sequence node) :media media))
                  node))
               ((plist-get node :children)
                (let ((sub (etaf-org--resolve-inline-media (plist-get node :children) session)))
                  (if (eq sub (plist-get node :children))
                      node
                    (setq changed t)
                    (plist-put (copy-sequence node) :children sub))))
               (t node)))
            inlines)))
      (if changed mapped inlines))))

(defun etaf-org--resolve-image-card-media (block session)
  "Attach pre-probed `:image-card-media' onto `image-card' special BLOCK."
  (if-let* ((src (plist-get (plist-get block :attrs) :src))
            ((and (stringp src) (not (string-blank-p src)))))
      (let* ((is-remote (etaf-doc-cache-http-url-p src))
             (path (if is-remote
                       (or (etaf-org-cache-image-path src) src)
                     (etaf-org--link-file src (plist-get session :dir))))
             (probe (and path (not (etaf-doc-cache-http-url-p path))
                         (etaf-media-probe path)))
             (media (list :path path
                          :src src
                          :remote-url (when is-remote src)
                          :kind (or (and probe (plist-get probe :kind)) 'image)
                          :exists (and probe (plist-get probe :exists) t)
                          :width (and probe (plist-get probe :width))
                          :height (and probe (plist-get probe :height))
                          :playable (and probe (plist-get probe :playable) t))))
        (if (equal media (plist-get block :image-card-media))
            block
          (plist-put (copy-sequence block) :image-card-media media)))
    block))

(defun etaf-org--resolve-table-cell-media (cell session)
  "Resolve image media inside table CELL for SESSION.
Returns `(CELL . CHANGED-P)'."
  (let* ((inlines (plist-get cell :inlines))
         (non-blank (cl-remove-if
                     (lambda (n)
                       (and (eq (plist-get n :type) 'text)
                            (string-blank-p (or (plist-get n :text) ""))))
                     inlines))
         (sole-link-p (= 1 (length non-blank)))
         (cell-changed nil)
         (new-inlines
          (mapcar
           (lambda (node)
             (if (and (eq (plist-get node :type) 'link)
                      (or (null (plist-get node :desc)) sole-link-p))
                 (if-let* ((media (etaf-org--resolve-image-link node session)))
                     (if (equal media (plist-get node :media))
                         node
                       (setq cell-changed t)
                       (plist-put (copy-sequence node) :media media))
                   node)
               node))
           inlines)))
    (if cell-changed
        (cons (plist-put (copy-sequence cell) :inlines new-inlines) t)
      (cons cell nil))))

(defun etaf-org--resolve-table-row-media (row session)
  "Resolve image media inside table ROW for SESSION.
Returns `(ROW . CHANGED-P)'."
  (let ((row-changed nil)
        (new-cells nil))
    (dolist (cell (plist-get row :cells))
      (let ((res (etaf-org--resolve-table-cell-media cell session)))
        (when (cdr res) (setq row-changed t))
        (push (car res) new-cells)))
    (if row-changed
        (cons (plist-put (copy-sequence row) :cells (nreverse new-cells)) t)
      (cons row nil))))

(defun etaf-org--resolve-table-media (block session)
  "Attach `:media' descriptors onto image links inside Org table BLOCK."
  (let ((changed nil)
        (new-rows nil))
    (dolist (row (plist-get block :rows))
      (let ((res (etaf-org--resolve-table-row-media row session)))
        (when (cdr res) (setq changed t))
        (push (car res) new-rows)))
    (if changed
        (plist-put (copy-sequence block) :rows (nreverse new-rows))
      block)))

(defun etaf-org--resolve-media-block (block session)
  "Attach `:media' descriptor onto BLOCK when it displays images, audio or videos."
  (cond
   ((eq (plist-get block :type) 'table)
    (etaf-org--resolve-table-media block session))
   ((and (eq (plist-get block :type) 'special-block)
         (equal (downcase (or (plist-get block :name) "")) "image-card"))
    (etaf-org--resolve-image-card-media block session))
   (t
    (let ((link (etaf-org--lone-link block)))
      (cond
       ((and link (memq (plist-get link :kind) '(file other fuzzy attachment)))
        (let* ((target (plist-get link :target))
               (path (etaf-org--link-file target (plist-get session :dir)))
               (ext (and path (downcase (or (file-name-extension path) ""))))
               (image (member ext etaf-org--image-extensions))
               (video (member ext etaf-org--video-extensions))
               (audio (member ext etaf-org--audio-extensions)))
          (if (or image video audio)
              (let ((probe (etaf-media-probe path :kind (cond (video 'video) (audio 'audio)))))
                (plist-put (copy-sequence block) :media
                           (list :path path
                                 :kind (or (and (not audio) (plist-get probe :kind))
                                           (cond (video 'video) (audio 'audio) (t 'image)))
                                 :exists (and (or (plist-get probe :exists)
                                                  (and audio path (file-readable-p path)))
                                              t)
                                 :width (plist-get probe :width)
                                 :height (plist-get probe :height)
                                 :duration (plist-get probe :duration)
                                 :playable (and (or (plist-get probe :playable) audio) t)
                                 :attrs (plist-get block :attrs)
                                 :alt (or (plist-get (plist-get block :attrs) :alt)
                                          (when (plist-get link :desc)
                                            (etaf-org-inline-plain-text (plist-get link :desc)))))))
            block)))
       ;; Remote HTTP(S) video URL streams directly without image cache.
       ((and link (eq (plist-get link :kind) 'url)
             (etaf-doc-cache-video-url-p (plist-get link :target)))
        (let* ((url (plist-get link :target))
               (probe (etaf-media-probe url :kind 'video)))
          (plist-put (copy-sequence block) :media
                     (list :path url
                           :remote-url url
                           :kind 'video
                           :exists nil
                           :width nil
                           :height nil
                           :duration nil
                           :playable (and (plist-get probe :playable) t)
                           :attrs (plist-get block :attrs)
                           :alt (or (plist-get (plist-get block :attrs) :alt)
                                    (when (plist-get link :desc)
                                      (etaf-org-inline-plain-text
                                       (plist-get link :desc))))))))
       ;; Remote image/animation URL cached on disk (fetched asynchronously only when mounted).
       ((and link (eq (plist-get link :kind) 'url)
             (etaf-org-cache--image-url-p (plist-get link :target)))
        (let* ((url (plist-get link :target))
               (cached (etaf-org-cache-image-path url))
               (probe (and cached (etaf-media-probe cached))))
          (plist-put (copy-sequence block) :media
                     (list :path (or cached url)
                           :remote-url url
                           :kind (or (and probe (plist-get probe :kind)) 'image)
                           :exists (and probe (plist-get probe :exists))
                           :width (and probe (plist-get probe :width))
                           :height (and probe (plist-get probe :height))
                           :playable (and probe (plist-get probe :playable))
                           :attrs (plist-get block :attrs)
                           :alt (plist-get (plist-get block :attrs) :alt)))))
       ;; Non-lone paragraph: attach inline media onto any bare image links.
       ((and (eq (plist-get block :type) 'paragraph)
             (plist-get block :inlines))
        (let* ((old (plist-get block :inlines))
               (next (etaf-org--resolve-inline-media old session)))
          (if (eq next old) block (plist-put (copy-sequence block) :inlines next))))
       (t block))))))

(defun etaf-org--attach-block-assets (session document block env &optional section)
  "Attach media, L1 snapshots, cached typeset pictures and QR codes to BLOCK."
  (cond
   ((etaf-org-node-p block)
    (let ((copy (etaf-org-node-copy block)))
      (when-let* ((inner (etaf-org-node-block copy)))
        (setf (etaf-org-node-block copy)
              (etaf-org--attach-block-assets session document inner env section)))
      (when-let* ((kids (etaf-org-node-children copy)))
        (setf (etaf-org-node-children copy)
              (mapcar (lambda (ch)
                        (etaf-org--attach-block-assets session document ch env section))
                      kids)))
      copy))
   ((and (listp block) (keywordp (car block)))
    (let ((b (etaf-org--resolve-media-block block session)))
      (setq b (etaf-org-assets-attach-block session document b section))
      (setq b (etaf-org-typeset-attach b env))
      (setq b (etaf-org-qrcode-attach b))
      (when-let* ((kids (plist-get b :blocks)))
        (setq b (plist-put (copy-sequence b) :blocks
                           (mapcar (lambda (k)
                                     (etaf-org--attach-block-assets
                                      session document k env section))
                                   kids))))
      (when-let* ((children (plist-get b :children)))
        (setq b (plist-put (copy-sequence b) :children
                           (mapcar (lambda (ch)
                                     (if (or (etaf-org-node-p ch)
                                             (and (listp ch) (keywordp (car ch))))
                                         (etaf-org--attach-block-assets
                                          session document ch env section)
                                       ch))
                                   children))))
      (when-let* ((items (plist-get b :items)))
        (setq b (plist-put (copy-sequence b) :items
                           (mapcar (lambda (it)
                                     (plist-put (copy-sequence it) :blocks
                                                (mapcar (lambda (k)
                                                          (etaf-org--attach-block-assets
                                                           session document k env section))
                                                        (plist-get it :blocks))))
                                   items))))
      b))
   (t block)))

;;; ---------------------------------------------------------------------------
;;; Gallery media collection & Lightbox viewer
;;; ---------------------------------------------------------------------------

(defun etaf-org--video-or-file-p (path)
  "Return non-nil when PATH is a binary media/PDF file."
  (member (downcase (or (file-name-extension path) ""))
          (append etaf-org--video-extensions etaf-org--image-extensions '("pdf"))))

(defun etaf-org--gallery-video-playable-p ()
  "Return non-nil when `etaf-media-viewer' can decode videos."
  (or (and (fboundp 'etaf-video-mpv-available-p) (etaf-video-mpv-available-p))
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
  "Open SESSION's floating `etaf-media-viewer' at media PATH."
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

(provide 'etaf-org-model-media)
;;; etaf-org-model-media.el ends here
