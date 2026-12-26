;;; etaf-manual-reader-nav.el --- Scrolling and link navigation controller -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Runtime scrolling and link-following controller for the manual reader.
;; Keeps timer-scheduled post-render scroll synchronization out of pure view
;; modules and breaks upward dependencies from `etaf-manual-reader-model'.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-manual-reader-model)

(defconst etaf-manual-reader--article-ref 'etaf-manual-article-column
  "Host reference of the scrolling article column.")

(defconst etaf-manual-reader--nav-current-ref 'etaf-manual-nav-current
  "Host reference of the navigation row of the reading position.")

(defun etaf-manual-reader--runtime (session)
  "Return SESSION's mounted runtime, or nil."
  (when-let* ((buffer (plist-get session :buffer)))
    (and (buffer-live-p buffer)
         (etaf-runtime-for-buffer buffer))))

(defun etaf-manual-reader--scroll-ref (runtime ref &optional align)
  "Scroll REF into view in RUNTIME when mounted and present."
  (when (and runtime (etaf-runtime-mounted-p runtime)
             (etaf-runtime-host-props-for runtime ref))
    (condition-case _err
        (if align
            (etaf-scroll-into-view runtime ref align)
          (etaf-scroll-into-view runtime ref))
      ((etaf-event-error etaf-runtime-error user-error) nil))))

(defun etaf-manual-reader--scroll-to-node (session)
  "Scroll SESSION's article so its current section starts at the top.
The navigation column follows by the least distance that shows the row of
the reading position."
  (when-let* ((runtime (etaf-manual-reader--runtime session))
              ((etaf-runtime-mounted-p runtime)))
    (etaf-manual-reader--scroll-ref runtime etaf-manual-reader--nav-current-ref)
    (let ((node (etaf-manual-reader--read session :node)))
      (if node
          (let* ((anchor (plist-get (etaf-manual-reader--node-at session node)
                                    :anchor))
                 (ref (and anchor
                           (intern (format "etaf-manual-node-%s" anchor)))))
            (when ref
              (etaf-manual-reader--scroll-ref runtime ref 'start)))
        (when (etaf-runtime-host-props-for runtime etaf-manual-reader--article-ref)
          (condition-case _err
              (etaf-scroll-to runtime etaf-manual-reader--article-ref 0)
            ((etaf-event-error etaf-runtime-error user-error) nil)))))))

(defun etaf-manual-reader--after-navigation (session)
  "Scroll SESSION after the pending render settles and remember its place."
  (when-let* ((rt (etaf-manual-reader--runtime session)))
    (when (etaf-caret-active-p rt)
      (etaf-caret-exit rt)))
  (run-at-time 0 nil #'etaf-manual-reader--scroll-to-node session)
  (etaf-manual-reader--schedule-remember session))

(defun etaf-manual-reader--scroll-to-definition (session name)
  "Scroll SESSION's article to the definition card of NAME."
  (when-let* ((runtime (etaf-manual-reader--runtime session)))
    (let ((ref (intern (format "etaf-manual-definition-%s" name))))
      (etaf-manual-reader--scroll-ref runtime ref 'start))))

(defun etaf-manual-reader-scroll-to-definition (session name)
  "Scroll SESSION's article to the definition card of NAME, after rendering."
  (when-let* ((rt (etaf-manual-reader--runtime session)))
    (when (etaf-caret-active-p rt)
      (etaf-caret-exit rt)))
  (etaf-manual-reader-reveal-definition session name)
  (run-at-time 0 nil #'etaf-manual-reader--scroll-to-definition session name))

(defun etaf-manual-reader--follow-symbol (session name)
  "Move SESSION to the definition entry of symbol NAME, or report it."
  (let ((definition (gethash name (etaf-manual-reader--definition-table session))))
    (if (not definition)
        (etaf-manual-reader-message session (format "手册里没有 %s 的定义" name))
      (etaf-manual-reader-goto
       session (plist-get definition :chapter)
       (etaf-manual-reader--node-for-line session (plist-get definition :line)
                                          (plist-get definition :chapter)))
      (etaf-manual-reader-scroll-to-definition session (plist-get definition :name))
      (etaf-manual-reader-message
       session (format "已跳转：%s 的定义" (plist-get definition :name))))))

(defun etaf-manual-reader-follow (session url)
  "Open URL from SESSION's document.
In-document anchors, links to another chapter and symbol links stay inside
the reader; anything else goes to the browser."
  (cond
   ((string-prefix-p "manual-symbol:" url)
    (etaf-manual-reader--follow-symbol session (substring url (length "manual-symbol:"))))
   ((string-prefix-p "#" url)
    (etaf-manual-reader--goto-anchor session (substring url 1)))
   ((string-match "\\`\\([^#]+\\)\\(?:#\\(.*\\)\\)?\\'" url)
    (let* ((file (match-string 1 url))
           (anchor (match-string 2 url))
           (id (intern (file-name-base file))))
      (cond
       ((etaf-manual-reader--chapter session id)
        (etaf-manual-reader-goto session id)
        (when (and anchor (not (string-empty-p anchor)))
          (etaf-manual-reader--goto-anchor session anchor)))
       ((string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" url)
        (browse-url url))
       (t (etaf-manual-reader-message session (format "找不到章节 %s" file))))))
   (t (browse-url url))))

(provide 'etaf-manual-reader-nav)
;;; etaf-manual-reader-nav.el ends here
