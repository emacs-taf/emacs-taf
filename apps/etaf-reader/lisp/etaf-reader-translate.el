;;; etaf-reader-translate.el --- Optional etaf-translate provider for etaf-reader -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Decoupled virtualized-page content provider for `etaf-translate', owned by
;; `etaf-reader'.  Reconstructs logical paragraphs from fixed 1-line visual
;; slots (`reader-line-*') and attaches bilingual companions without clipping.
;; Registers lazily when `etaf-translate' is loaded so `etaf-reader' keeps zero
;; hard dependency on `etaf-translate'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)

(declare-function etaf-translate-register-provider "etaf-translate" (name &rest spec))
(declare-function etaf-translate-provider-tree "etaf-translate" (runtime))
(declare-function etaf-translate-provider-present "etaf-translate" (runtime updates))
(declare-function etaf-translate-provider-clear "etaf-translate" (runtime))
(declare-function etaf-translate-text-meaningful-p "etaf-translate" (text))
(declare-function etaf-translate-text-matches-target-p "etaf-translate" (text target-lang))
(declare-function etaf-translate-make-unit "etaf-translate" (&rest args))
(declare-function etaf-translate-unit-host-id "etaf-translate" (unit))
(declare-function etaf-translate-render-companion "etaf-translate" (runtime unit translated &optional style))

(defun etaf-reader--translate-collect-lines (host-tree)
  "Collect `(SLOT HOST-ID TEXT GEO)' entries from `etaf-reader' HOST-TREE."
  (let ((lines nil))
    (cl-labels
        ((node-text (node)
           (if (eq (plist-get node :tag) 'text)
               (or (plist-get node :text) "")
             (mapconcat #'node-text (plist-get node :children) "")))
         (walk (nodes)
           (dolist (node nodes)
             (let* ((props (plist-get node :props))
                    (id-str (plist-get props :id)))
               (if (and (stringp id-str)
                        (string-match "\\`reader-line-\\([0-9]+\\)\\'" id-str))
                   (push (list (string-to-number (match-string 1 id-str))
                               (plist-get node :id)
                               (node-text node)
                               (plist-get node :geometry))
                         lines)
                 (walk (plist-get node :children)))))))
      (walk host-tree))
    (sort lines (lambda (a b) (< (car a) (car b))))))

(defun etaf-reader--translate-match-p (runtime _buffer)
  "Return non-nil when RUNTIME appears to be a mounted `etaf-reader' page."
  (and runtime
       (etaf-runtime-mounted-p runtime)
       (not (null (etaf-reader--translate-collect-lines
                   (etaf-translate-provider-tree runtime))))))

(defun etaf-reader--translate-join-lines (texts)
  "Join pre-wrapped visual lines TEXTS cleanly into one logical paragraph."
  (let ((out ""))
    (dolist (raw texts)
      (let ((s (string-trim raw)))
        (unless (string-empty-p s)
          (cond
           ((string-empty-p out) (setq out s))
           ((and (string-suffix-p "-" out)
                 (> (length out) 1)
                 (string-match-p "\\`[a-z]" s))
            ;; De-hyphenate wrapped English word break.
            (setq out (concat (substring out 0 -1) s)))
           (t
            (let* ((last-ch (aref out (1- (length out))))
                   (first-ch (aref s 0))
                   (cjk-join (and (> last-ch 127) (> first-ch 127))))
              (setq out (concat out (if cjk-join "" " ") s))))))))
    out))

(defun etaf-reader--translate-extract (runtime policy)
  "Group `etaf-reader' fixed visual line slots into logical paragraph units."
  (let* ((lines (etaf-reader--translate-collect-lines
                 (etaf-translate-provider-tree runtime)))
         (target-lang (plist-get policy :target-lang))
         (max-len (cl-loop for l in lines maximize (length (string-trim (nth 2 l)))
                           into m finally return (max 24 (or m 24))))
         (cur-texts nil)
         (cur-last-id nil)
         (cur-last-geo nil)
         (units nil))
    (cl-labels
        ((flush-para ()
           (when (and cur-texts cur-last-id)
             (let ((joined (etaf-reader--translate-join-lines (nreverse cur-texts))))
               (when (and (etaf-translate-text-meaningful-p joined)
                          (not (etaf-translate-text-matches-target-p joined target-lang)))
                 (push (etaf-translate-make-unit
                        :id cur-last-id
                        :text joined
                        :kind 'paragraph
                        :geometry cur-last-geo)
                       units))))
           (setq cur-texts nil cur-last-id nil cur-last-geo nil)))
      (dolist (line lines)
        (let* ((hid (nth 1 line))
               (raw (or (nth 2 line) ""))
               (trimmed (string-trim raw))
               (indented (string-match-p "\\`\\(?:  \\|\t\\|\u3000\\)" raw)))
          (cond
           ((string-blank-p trimmed)
            (flush-para))
           (t
            (when (and cur-texts indented)
              (flush-para))
            (push raw cur-texts)
            (setq cur-last-id hid
                  cur-last-geo (nth 3 line))
            ;; End paragraph early when a noticeably short line ends a sentence.
            (when (and (< (length trimmed) (* 0.72 max-len))
                       (string-match-p "[.!?。！？\"”'’]\\'" trimmed))
              (flush-para))))))
      (flush-para))
    (nreverse units)))

(defun etaf-reader--translate-apply (runtime unit translated mode style)
  "Attach TRANSLATED bilingual companion cleanly below UNIT's anchor line."
  (let* ((hid (etaf-translate-unit-host-id unit))
         (eff-style (if (eq mode 'replace) 'muted style))
         (view (etaf-translate-render-companion runtime unit translated eff-style)))
    ;; Always attach `companion-after' outside the 1lh clipped line box.
    (etaf-translate-provider-present
     runtime
     (list (cons hid (when view (list :mode 'companion-after :view view)))))))

(defun etaf-reader--translate-clear (runtime)
  "Restore `etaf-reader' lines by clearing `etaf-translate' presentations."
  (etaf-translate-provider-clear runtime))

(with-eval-after-load 'etaf-translate
  (when (fboundp 'etaf-translate-register-provider)
    (etaf-translate-register-provider
     'etaf-reader
     :match #'etaf-reader--translate-match-p
     :extract #'etaf-reader--translate-extract
     :apply #'etaf-reader--translate-apply
     :clear #'etaf-reader--translate-clear)))

(provide 'etaf-reader-translate)
;;; etaf-reader-translate.el ends here
