;;; etaf-md-nav.el --- Outline navigation, links, footnotes and gallery -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Document outline lookup, heading jump, anchor/URL/file opening, footnote
;; round-trip jumping and media lightbox gallery collection for `etaf-md'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-media)
(require 'etaf-doc)
(require 'etaf-shell)
(require 'etaf-md-cache)
(require 'etaf-md-parse)

(declare-function etaf-md--ref "etaf-md-model" (session key))
(declare-function etaf-md--read "etaf-md-model" (session key))
(declare-function etaf-md--write "etaf-md-model" (session key value))
(declare-function etaf-md--heading-ref "etaf-md-views" (id))
(declare-function etaf-md--remote-url-p "etaf-md-media" (url))
(declare-function etaf-md-open "etaf-md-app" (&optional source))
(declare-function url-unhex-string "url-util" (string))

(defvar etaf-md-media-lightbox)

(defvar etaf-md--locating-from-outline nil
  "Non-nil while navigating from a click or activation inside `*ETAF Outline*'.")

;;; ---------------------------------------------------------------------------
;;; Outline & heading navigation
;;; ---------------------------------------------------------------------------

(defun etaf-md-outline (session)
  "Return SESSION's outline as a list of (LEVEL TEXT ID)."
  (copy-tree (plist-get (etaf-md--read session :document) :outline)))

(defun etaf-md--heading-match-forward (text)
  "Search forward for heading TEXT at the start of a line."
  (let ((found nil))
    (while (and (not found) (search-forward text nil t))
      (let ((line-start (line-beginning-position)))
        (when (string-match-p
               "\\`[ \t│]*\\'"
               (buffer-substring-no-properties line-start (match-beginning 0)))
          (setq found (match-beginning 0)))))
    found))

(defun etaf-md--heading-position-from-bounds (bounds text)
  "Return the buffer position of heading TEXT within host BOUNDS `(BEG . END)'."
  (when (and (consp bounds) (integerp (car bounds)) (integerp (cdr bounds)))
    (let ((beg (max (point-min) (min (point-max) (car bounds))))
          (end (max (point-min) (min (point-max) (cdr bounds)))))
      (save-excursion
        (goto-char beg)
        (if (and (stringp text) (not (string-empty-p text))
                 (search-forward text end t))
            (match-beginning 0)
          beg)))))

(defun etaf-md--heading-positions (session)
  "Return SESSION's heading buffer positions as a list of (INDEX . POSITION)."
  (let ((buffer (plist-get session :buffer))
        (outline (etaf-md-outline session)))
    (when (buffer-live-p buffer)
      (let ((runtime (etaf-runtime-for-buffer buffer)))
        (with-current-buffer buffer
          (save-excursion
            (goto-char (point-min))
            (cl-loop for entry in outline
                     for index from 0
                     for ref = (etaf-md--heading-ref (nth 2 entry))
                     for bounds = (and runtime ref
                                       (etaf-host-ref-bounds runtime ref))
                     for position =
                     (if runtime
                         (etaf-md--heading-position-from-bounds
                          bounds (nth 1 entry))
                       (etaf-md--heading-match-forward (nth 1 entry)))
                     when position collect (cons index position))))))))

(defun etaf-md--scrollable-ancestor-p (runtime ref)
  "Return non-nil when REF sits inside a scrolling Host in RUNTIME."
  (let* ((ancestries (etaf-runtime-host-ancestries runtime (list ref)))
         (lineage (cdr (gethash ref ancestries))))
    (cl-some (lambda (anc)
               (memq (plist-get (etaf-runtime-host-props-for runtime anc) :overflow)
                     '(scroll auto)))
             lineage)))

(defun etaf-md--toc-row-ref (index)
  "Return the static host ref symbol for TOC row INDEX."
  (when (integerp index)
    (etaf-doc-outline-row-ref index "etaf-md-toc-row")))

(defun etaf-md--sync-outline-viewport (session index &optional keep-viewport)
  "Sync SESSION's open outline buffer to heading INDEX."
  (etaf-doc-outline-sync-viewport
   (plist-get session :toc-buffer)
   (etaf-md--toc-row-ref index)
   keep-viewport
   (lambda () (eql index (etaf-md--read session :toc-active)))))

(defun etaf-md-locate (session index)
  "Move point to SESSION's outline heading INDEX and bring it into view."
  (let* ((buffer (plist-get session :buffer))
         (outline (etaf-md-outline session))
         (entry (and (integerp index) (>= index 0) (nth index outline)))
         (runtime (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
         (ref (and entry (etaf-md--heading-ref (nth 2 entry))))
         (keep-outline-vp etaf-md--locating-from-outline)
         (in-scroller nil))
    (when (and entry (buffer-live-p buffer))
      (plist-put session :resize-anchor nil)
      (plist-put session :locate-gen (1+ (or (plist-get session :locate-gen) 0)))
      (when (etaf-md--ref session :toc-active)
        (etaf-md--write session :toc-active index)
        (etaf-md--sync-outline-viewport session index keep-outline-vp))
      (when (and runtime (etaf-runtime-mounted-p runtime)
                 ref (etaf-runtime-host-props-for runtime ref))
        (setq in-scroller (etaf-md--scrollable-ancestor-p runtime ref))
        (when in-scroller
          (etaf-scroll-into-view runtime ref 'start)
          (etaf-runtime-flush runtime)))
      (let ((position (cdr (assq index (etaf-md--heading-positions session)))))
        (when position
          (let ((win (get-buffer-window buffer t)))
            (with-current-buffer buffer
              (push-mark (point) t)
              (goto-char position)
              (when (window-live-p win)
                (set-window-point win position)
                (unless in-scroller
                  (with-selected-window win
                    (goto-char position)
                    (recenter 0))))))
          position)))))

(defun etaf-md--adjacent-heading (session direction)
  "Move point to the next outline heading in DIRECTION (1 or -1)."
  (let* ((positions (etaf-md--heading-positions session))
         (buffer (plist-get session :buffer))
         (point-now (if (buffer-live-p buffer)
                        (with-current-buffer buffer (point))
                      0))
         (target
          (if (> direction 0)
              (car (cl-find-if (lambda (cell) (> (cdr cell) point-now)) positions))
            (car (car (last (cl-remove-if-not
                             (lambda (cell) (< (cdr cell) point-now))
                             positions)))))))
    (when target
      (etaf-md-locate session target))))

;;; ---------------------------------------------------------------------------
;;; Opening targets & footnotes
;;; ---------------------------------------------------------------------------

(defun etaf-md--locate-anchor (session anchor)
  "Move point to SESSION's heading whose anchor is ANCHOR."
  (let ((names (delq nil (list anchor
                               (when (and (stringp anchor) (fboundp 'url-unhex-string))
                                 (url-unhex-string anchor))))))
    (cl-loop for entry in (etaf-md-outline session)
             for index from 0
             when (member (nth 2 entry) names)
             return (etaf-md-locate session index)
             finally (message "No heading matches #%s" anchor))))

(defun etaf-md--locate-pending (buffer anchor)
  "Move point in BUFFER to ANCHOR once its page is painted."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((state (etaf-app-state)))
        (when (and (listp state) (etaf-ref-p (plist-get state :document)))
          (when-let* ((runtime (etaf-runtime-for-buffer buffer)))
            (etaf-runtime-flush runtime))
          (etaf-md--locate-anchor state anchor))))))

(defun etaf-md--open-file (path)
  "Open PATH with the operating system's default application."
  (let ((opener (pcase system-type
                  ('darwin "open")
                  ('gnu/linux "xdg-open")
                  (_ nil))))
    (if (and opener (executable-find opener))
        (call-process opener nil 0 nil path)
      (browse-url-of-file path))))

(defun etaf-md--open-media (session kind path)
  "Ask SESSION's `:on-media' callback to handle media PATH of KIND."
  (when-let* ((handler (plist-get session :on-media)))
    (funcall handler kind path)))

(defun etaf-md--open-url (session url)
  "Open URL referenced by SESSION's document."
  (let ((handler (plist-get session :on-link)))
    (unless (and handler (funcall handler url))
      (let* ((fragment nil)
             (target (if (string-match "\\`\\([^#]*\\)#\\(.+\\)\\'" url)
                         (prog1 (match-string 1 url)
                           (setq fragment (match-string 2 url)))
                       url)))
        (cond
         ((string-empty-p target)
          (when fragment (etaf-md--locate-anchor session fragment)))
         ((etaf-md--remote-url-p target) (browse-url target))
         (t
          (let ((path (expand-file-name target (or (plist-get session :dir)
                                                   default-directory))))
            (cond
             ((and (string-match-p etaf-md--markdown-file-regexp path)
                   (file-readable-p path))
              (let ((buffer (etaf-md-open path)))
                (when (and fragment (buffer-live-p buffer))
                  (run-at-time 0 nil #'etaf-md--locate-pending buffer fragment))))
             ((file-exists-p path)
              (let ((kind (etaf-media-kind path)))
                (if (memq kind '(video audio))
                    (unless (etaf-md--open-lightbox session path nil kind)
                      (etaf-md--open-file path))
                  (find-file-other-window path))))
             (t (message "File not found: %s" path))))))))))

(defun etaf-md--footnote-ref (label)
  "Return the host ref symbol naming footnote definition LABEL."
  (when (and (stringp label) (not (string-empty-p label)))
    (intern (format "etaf-md-footnote-%s" label))))

(defun etaf-md--footnote-fallback-pos (session label)
  "Find footnote definition LABEL position by backward search in current buffer."
  (save-excursion
    (goto-char (point-max))
    (let* ((fns (plist-get (etaf-md--read session :document) :footnotes))
           (entry (cl-find label fns
                           :key (lambda (fn) (plist-get fn :label))
                           :test #'equal))
           (needle (format "[%s] " (or (and entry (plist-get entry :number)) label))))
      (when (search-backward needle nil t)
        (match-beginning 0)))))

(defun etaf-md--jump-footnote (session label)
  "Move point to footnote definition LABEL in SESSION's buffer."
  (let* ((buffer (plist-get session :buffer))
         (runtime (and (buffer-live-p buffer) (etaf-runtime-for-buffer buffer)))
         (ref (etaf-md--footnote-ref label))
         (in-scroller nil))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (let ((origin (point)))
          (when-let* ((origins (plist-get session :footnote-origins))
                      ((hash-table-p origins)))
            (puthash label origin origins))
          (when (and runtime (etaf-runtime-mounted-p runtime)
                     ref (etaf-runtime-host-props-for runtime ref))
            (setq in-scroller (etaf-md--scrollable-ancestor-p runtime ref))
            (when in-scroller
              (etaf-scroll-into-view runtime ref 'start)))
          (let ((position (or (and runtime ref (etaf-host-ref-position runtime ref))
                              (etaf-md--footnote-fallback-pos session label))))
            (if position
                (with-selected-window (or (get-buffer-window buffer t) (selected-window))
                  (with-current-buffer buffer
                    (push-mark origin t)
                    (goto-char position)
                    (unless in-scroller (recenter 0)))
                  position)
              (message "Footnote %s not found" label))))))))

(defun etaf-md--jump-footnote-back (session label)
  "Return from footnote definition LABEL back to its saved reference position."
  (let ((buffer (plist-get session :buffer))
        (origins (plist-get session :footnote-origins)))
    (when (and (buffer-live-p buffer) (hash-table-p origins))
      (if-let* ((origin (gethash label origins)))
          (with-selected-window (or (get-buffer-window buffer t) (selected-window))
            (with-current-buffer buffer
              (push-mark (point) t)
              (goto-char (max (point-min) (min (point-max) origin)))
              (recenter)))
        (message "没有记录脚注 %s 的引用位置" label)))))

;;; ---------------------------------------------------------------------------
;;; Gallery & media lightbox
;;; ---------------------------------------------------------------------------

(defun etaf-md--gallery-html-attr (tag name)
  "Return HTML attribute NAME value from TAG, or nil."
  (let ((case-fold-search t))
    (cond
     ((string-match (format "\\b%s[ \t]*=[ \t]*[\"']\\([^\"']*\\)[\"']" name) tag)
      (match-string 1 tag))
     ((string-match (format "\\b%s[ \t]*=[ \t]*\\([^ \t\n\r\"'=<>`/]+\\)" name) tag)
      (match-string 1 tag)))))

(defun etaf-md--gallery-video-playable-p ()
  "Return non-nil when `etaf-media-viewer' can decode videos in this session."
  (or (and (fboundp 'etaf-video-available-p) (etaf-video-available-p))
      (and (executable-find "ffmpeg") t)))

(defun etaf-md--gallery-add-item (url caption declared-kind loop-p dir video-ok seen)
  "Probe URL and return one gallery item plist, or nil if unavailable or seen."
  (when (and (stringp url) (not (string-empty-p (string-trim url))))
    (let* ((clean (string-trim url))
           (remote (etaf-md--remote-url-p clean))
           (hint-kind (if (eq declared-kind 'video) 'video (etaf-media-kind clean)))
           (cached (and remote (not (eq hint-kind 'video))
                        (etaf-md-cache-image-path clean)))
           (target (cond
                    (cached cached)
                    ((not remote)
                     (expand-file-name
                      (if (string-prefix-p "file://" clean) (substring clean 7) clean)
                      dir))
                    ((and (eq hint-kind 'video) (etaf-doc-cache-http-url-p clean) video-ok)
                     clean)))
           (probe (and target (etaf-media-probe target :kind declared-kind)))
           (kind (and probe (plist-get probe :kind)))
           (ready (and probe
                       (pcase kind
                         ((or 'image 'animation) (plist-get probe :exists))
                         ('audio (or (plist-get probe :exists) (plist-get probe :remote)))
                         ('video (and video-ok
                                      (or (plist-get probe :exists)
                                          (plist-get probe :remote))))))))
      (when (and ready target (not (gethash target seen)))
        (puthash target t seen)
        (let ((size (when (and (plist-get probe :width) (plist-get probe :height))
                      (cons (plist-get probe :width) (plist-get probe :height))))
              (dur (plist-get probe :duration)))
          (append (list :kind kind
                        :src target
                        :caption (or (and (stringp caption)
                                          (not (string-empty-p caption))
                                          caption)
                                     (if (plist-get probe :remote)
                                         target
                                       (file-name-nondirectory target))))
                  (when size (list :source-size size))
                  (when dur (list :duration dur))
                  (when loop-p (list :loop t))))))))

(defun etaf-md--gallery-html-items (text add-fn)
  "Scan HTML TEXT for `<img>', `<video>' and `<audio>' tags calling ADD-FN."
  (when (stringp text)
    (let ((pos 0) (case-fold-search t))
      (while (string-match "<\\(img\\|video\\|audio\\)\\b[^>]*>" text pos)
        (let* ((tag (match-string 0 text))
               (is-video (string-match-p "\\`<video\\b" tag))
               (is-audio (string-match-p "\\`<audio\\b" tag))
               (tag-end (match-end 0))
               (src (or (etaf-md--gallery-html-attr tag "src")
                        (when (and (or is-video is-audio)
                                   (string-match "<source\\b[^>]*>" text tag-end))
                          (etaf-md--gallery-html-attr (match-string 0 text) "src"))))
               (alt (or (etaf-md--gallery-html-attr tag "alt")
                        (etaf-md--gallery-html-attr tag "title")))
               (loop-p (and (or is-video is-audio)
                            (string-match-p
                             "\\bloop\\b"
                             (replace-regexp-in-string "\"[^\"]*\"\\|'[^']*'" "" tag)))))
          (setq pos tag-end)
          (when src
            (funcall add-fn src alt (cond (is-video 'video) (is-audio 'audio)) loop-p)))))))

(defun etaf-md--collect-gallery-media (session)
  "Collect viewable image, animation and video items in SESSION for lightbox."
  (let ((dir (or (plist-get session :dir) default-directory))
        (video-ok (etaf-md--gallery-video-playable-p))
        (items nil)
        (seen (make-hash-table :test #'equal)))
    (cl-labels
        ((add (url caption &optional declared-kind loop-p)
           (when-let* ((it (etaf-md--gallery-add-item
                            url caption declared-kind loop-p dir video-ok seen)))
             (push it items)))
         (walk-inline (node)
           (when (and (listp node) (keywordp (car node)))
             (pcase (plist-get node :type)
               ('image (add (plist-get node :url) (plist-get node :alt)))
               ('html (etaf-md--gallery-html-items (plist-get node :text) #'add)))
             (dolist (ch (plist-get node :children)) (walk-inline ch))))
         (walk-block (b)
           (when (and (listp b) (keywordp (car b)))
             (when-let* ((pic (plist-get b :picture)))
               (add pic (or (plist-get b :lang) "图表")))
             (pcase (plist-get b :type)
               ((or 'paragraph 'heading)
                (dolist (ch (plist-get b :children)) (walk-inline ch)))
               ('html-block
                (etaf-md--gallery-html-items (plist-get b :text) #'add))
               ('table
                (dolist (cell (plist-get b :header))
                  (dolist (ch cell) (walk-inline ch)))
                (dolist (row (plist-get b :rows))
                  (dolist (cell row) (dolist (ch cell) (walk-inline ch)))))
               ('container
                (when (equal (plist-get b :name) "image-card")
                  (let ((attrs (plist-get b :attrs)))
                    (add (plist-get attrs :src) (plist-get attrs :title))))
                (dolist (ch (plist-get b :children)) (walk-block ch)))
               ((or 'blockquote 'list-item)
                (dolist (ch (plist-get b :children)) (walk-block ch)))
               ('list
                (dolist (it (plist-get b :items))
                  (dolist (ch (plist-get it :children)) (walk-block ch))))))))
      (dolist (entry (plist-get session :entries))
        (walk-block (plist-get entry :block))))
    (nreverse items)))

(defun etaf-md--open-lightbox (session path &optional caption kind loop-p start-position)
  "Open SESSION's floating `etaf-media-viewer' at media PATH."
  (let* ((buf (and session (plist-get session :buffer)))
         (win (and (buffer-live-p buf) (get-buffer-window buf t)))
         (frame (and (window-live-p win) (window-frame win)))
         (use-lb (pcase etaf-md-media-lightbox
                   ('t t)
                   ('auto (plist-get (etaf-display-capabilities frame) :pixels))
                   (_ nil)))
         (probe (and (stringp path) (etaf-media-probe path :kind kind)))
         (eff-kind (or kind (and probe (plist-get probe :kind)) 'image))
         (can-open (and use-lb (buffer-live-p buf) (stringp path)
                        (pcase eff-kind
                          ('video (and (etaf-md--gallery-video-playable-p)
                                       (or (file-readable-p path)
                                           (etaf-doc-cache-http-url-p path))))
                          ('audio (or (file-readable-p path)
                                      (etaf-doc-cache-http-url-p path)))
                          (_ (file-readable-p path))))))
    (when can-open
      (when-let* ((vref (etaf-md--ref session :video-active)))
        (when (etaf-value vref) (etaf-set-value vref nil)))
      (let* ((items (etaf-md--collect-gallery-media session))
             (size (when (and probe (plist-get probe :width) (plist-get probe :height))
                     (cons (plist-get probe :width) (plist-get probe :height))))
             (dur (and probe (plist-get probe :duration)))
             (idx (or (cl-position path items
                                   :key (lambda (it) (plist-get it :src))
                                   :test #'equal)
                      (let ((entry (append
                                    (list :kind eff-kind :src path
                                          :caption (or (and (stringp caption)
                                                            (not (string-empty-p caption))
                                                            caption)
                                                       (if (etaf-doc-cache-http-url-p path)
                                                           path
                                                         (file-name-nondirectory path))))
                                    (when size (list :source-size size))
                                    (when dur (list :duration dur))
                                    (when loop-p (list :loop t)))))
                        (setq items (append items (list entry)))
                        (1- (length items))))))
        (etaf-md--write session :lightbox
                        (append (list :items items :index idx)
                                (when (and (numberp start-position) (> start-position 0))
                                  (list :start-position (float start-position)))))
        t))))

(provide 'etaf-md-nav)
;;; etaf-md-nav.el ends here
