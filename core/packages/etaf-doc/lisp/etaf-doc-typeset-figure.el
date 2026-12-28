;;; etaf-doc-typeset-figure.el --- External SVG runners & unified figure view -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Async external `dot'/`graphviz' and `plantuml' SVG diagram runners and
;; unified cached formula/diagram figure View rendering for `etaf-doc'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-cache)
(require 'etaf-doc-typeset)

(defvar etaf-doc-typeset--external-running (make-hash-table :test #'equal)
  "External diagram cache keys currently executing asynchronously.")

;;; ---------------------------------------------------------------------------
;;; Async external diagram runners (`dot'/`graphviz' and `plantuml')
;;; ---------------------------------------------------------------------------

(defun etaf-doc-typeset--normalize-external-kind (kind)
  "Normalize external diagram KIND to `dot' or `plantuml', or nil."
  (let ((name (downcase (if (symbolp kind) (symbol-name kind) (format "%s" kind)))))
    (pcase name
      ((or "dot" "graphviz") 'dot)
      ("plantuml" 'plantuml)
      (_ nil))))

(defun etaf-doc-typeset--unsafe-external-source-p (norm source)
  "Return error message when external diagram SOURCE of NORM has unsafe directives."
  (let ((case-fold-search t))
    (pcase norm
      ('plantuml
       (cond
        ((string-match-p
          "^[ \t]*!\\(?:include\\(?:_many\\|_once\\|url\\|sub\\)?\\|import\\)\\b"
          source)
         "plantuml source contains forbidden !include/!import directive")
        ((string-match-p
          "%\\(?:load_json\\|getenv\\|file_exists\\|dirpath\\|filename\\)\\b"
          source)
         "plantuml source contains forbidden filesystem/env preprocessor call")))
      ('dot
       (cond
        ((string-match-p "\\b\\(?:image\\|shapefile\\)[ \t\r\n]*=" source)
         "graphviz source contains forbidden image/shapefile attribute")
        ((string-match-p "<img\\b[^>]*\\bsrc[ \t\r\n]*=" source)
         "graphviz source contains forbidden HTML <img> src attribute"))))))

(defun etaf-doc-typeset-external-available-p (kind)
  "Return non-nil when external diagram engine KIND is on `exec-path'.
KIND may be `dot', `graphviz' or `plantuml'."
  (when-let* ((norm (etaf-doc-typeset--normalize-external-kind kind)))
    (and (executable-find (if (eq norm 'dot) "dot" "plantuml")) t)))

(defun etaf-doc-typeset--finish-external (key norm dir tmpdir ink page-bg
                                              live-p on-done on-error res)
  "Finalize external diagram job KEY of NORM in TMPDIR from process RES."
  (unwind-protect
      (when (or (null live-p) (funcall live-p))
        (let* ((ok (and (eq (plist-get res :status) 'exit)
                        (eql (plist-get res :exit) 0)))
               (svg (when ok
                      (if (eq norm 'dot)
                          (plist-get res :output)
                        (let ((out-svg (expand-file-name "diagram.svg" tmpdir)))
                          (when (file-readable-p out-svg)
                            (with-temp-buffer
                              (insert-file-contents out-svg)
                              (buffer-string))))))))
          (if (and (stringp svg) (string-match-p "<svg\\b" svg))
              (condition-case err
                  (let* ((tinted (etaf-doc-typeset-tint-svg svg ink page-bg))
                         (path (etaf-doc-typeset-write-svg dir key tinted)))
                    (etaf-doc-typeset-clear-failed key)
                    (when (functionp on-done)
                      (run-at-time 0 nil on-done path)))
                (error
                 (let ((msg (error-message-string err)))
                   (etaf-doc-typeset-record-failure key msg)
                   (when (functionp on-error) (funcall on-error msg)))))
            (let ((msg (or (plist-get res :message)
                           (format "%s diagram render failed" norm))))
              (etaf-doc-typeset-record-failure key msg)
              (when (functionp on-error) (funcall on-error msg))))))
    (when (file-directory-p tmpdir)
      (condition-case _
          (delete-directory tmpdir t)
        (file-error nil)))))

(defun etaf-doc-typeset-request-external (key kind source palette
                                              &optional cache-dir on-done
                                              on-error options)
  "Run `dot'/`graphviz' or `plantuml' asynchronously to SVG for KEY and SOURCE.
Retints monochrome strokes/fills for PALETTE, writes CACHE-DIR/KEY.svg
\(defaulting to `~/.cache/etaf-doc/typeset/'), and invokes `(ON-DONE PATH)' or
records a 120s TTL failure and invokes `(ON-ERROR MESSAGE)'.  OPTIONS accepts
`:timeout' (default 20), `:live-p' and `:force'.  Return job handle or nil."
  (let* ((norm (etaf-doc-typeset--normalize-external-kind kind))
         (prog (and norm (executable-find (if (eq norm 'dot) "dot" "plantuml"))))
         (dir (or cache-dir (etaf-doc-cache-directory 'typeset)))
         (live-p (plist-get options :live-p))
         (force (plist-get options :force)))
    (when (and prog
               (stringp source) (not (string-blank-p source))
               (or (null live-p) (funcall live-p))
               (not (gethash key etaf-doc-typeset--external-running))
               (or force (not (etaf-doc-typeset-failed-p key))))
      (if-let* ((reason (etaf-doc-typeset--unsafe-external-source-p norm source)))
          (progn
            (etaf-doc-typeset-record-failure key reason)
            (when (functionp on-error) (funcall on-error reason))
            nil)
        (make-directory dir t)
        (puthash key t etaf-doc-typeset--external-running)
        (let* ((colors (etaf-doc-typeset-page-colors palette))
               (ink (plist-get colors :ink))
               (page-bg (plist-get colors :page))
               (tmpdir (make-temp-file "etaf-doc-diag-" t))
               (src-file (expand-file-name
                          (if (eq norm 'plantuml) "diagram.puml" "diagram.dot")
                          tmpdir))
               (args (if (eq norm 'dot)
                         (list prog "-Tsvg" src-file)
                       (list prog "-DPLANTUML_SECURITY_PROFILE=SANDBOX"
                             "-tsvg" "-o" tmpdir src-file)))
               (env-vars (when (eq norm 'plantuml)
                           '("PLANTUML_SECURITY_PROFILE=SANDBOX"))))
          (with-temp-file src-file (insert source))
          (etaf-process-run
           args
           :name (format "etaf-doc-%s" norm)
           :timeout (or (plist-get options :timeout) 20)
           :environment env-vars
           :callback
           (lambda (res)
             (remhash key etaf-doc-typeset--external-running)
             (etaf-doc-typeset--finish-external
              key norm dir tmpdir ink page-bg live-p on-done on-error res))))))))

;;; ---------------------------------------------------------------------------
;;; Unified cached formula / diagram figure View
;;; ---------------------------------------------------------------------------

(defun etaf-doc-typeset-figure-view (kind path &optional options)
  "Render a cached formula or diagram SVG PATH of KIND as an ETAF View.
OPTIONS accepts `:width', `:viewport-width', `:scale', `:pixels', `:max-rows',
`:cell-metrics', `:palette', `:eq-number', `:caption', `:on-activate' and
`:help-echo'."
  (let* ((kind-name (downcase (if (symbolp kind) (symbol-name kind) (format "%s" kind))))
         (sym (or (intern-soft kind-name) kind-name))
         (measure (max 24 (or (plist-get options :width) 88)))
         (vp (or (plist-get options :viewport-width) measure))
         (max-w (if (eq sym 'math) measure (max measure (min 148 (- vp 4)))))
         (scale (float (or (plist-get options :scale)
                           (if (memq sym '(mermaid math))
                               etaf-doc-typeset--default-scale
                             1))))
         (raw-px (or (plist-get options :pixels)
                     (etaf-doc-typeset-image-pixels path)))
         (logical-px (when (consp raw-px)
                       (if (= scale 1.0)
                           raw-px
                         (cons (/ (car raw-px) scale)
                               (/ (cdr raw-px) scale)))))
         (max-rows (or (plist-get options :max-rows)
                       (if (eq sym 'math) 24 64)))
         (grid (etaf-doc-typeset-grid-for-pixels
                logical-px (- max-w 2) max-rows
                (plist-get options :cell-metrics)))
         (pal (plist-get options :palette))
         (muted (or (and pal
                         (plist-get (etaf-doc-typeset-page-colors pal) :muted))
                    "#59636e"))
         (image (etaf-node 'image
                           (list :src path
                                 :columns (car grid)
                                 :rows (cdr grid)
                                 :adapter 'auto)
                           nil)))
    (if (eq sym 'math)
        (let* ((eq-num (plist-get options :eq-number))
               (row (if (and (stringp eq-num) (not (string-empty-p eq-num)))
                        (etaf-node 'flex
                                   (list :width 'stretch :align-items 'center
                                         :justify-content 'space-between)
                                   (list (etaf-node 'box (list :width '(ch 4)) nil)
                                         image
                                         (etaf-node 'text (list :color muted)
                                                    (list eq-num))))
                      image)))
          (etaf-node 'column
                     (list :width 'stretch :max-width (list 'ch measure)
                           :cross-align 'center :translate 'no)
                     (list row)))
      (let* ((on-act (plist-get options :on-activate))
             (help (or (plist-get options :help-echo)
                       (format "%s（RET 预览/打开）"
                               (file-name-nondirectory (or path "")))))
             (cap-set (plist-member options :caption))
             (cap (if cap-set
                      (plist-get options :caption)
                    (format "▲ %s" sym)))
             (cap-view (cond
                        ((null cap) nil)
                        ((stringp cap)
                         (etaf-node 'text (list :color muted) (list cap)))
                        (t cap)))
             (pic-box (if (functionp on-act)
                          (etaf-node 'box
                                     (list :role 'button :tab-index 0
                                           :pointer 'hand :help-echo help
                                           :on-press (lambda ()
                                                       (funcall on-act path)))
                                     (list image))
                        image)))
        (etaf-node 'column
                   (list :width 'stretch :max-width (list 'ch max-w)
                         :cross-align 'center :item-gap '(lh 0) :translate 'no)
                   (delq nil (list pic-box cap-view)))))))

(provide 'etaf-doc-typeset-figure)
;;; etaf-doc-typeset-figure.el ends here
