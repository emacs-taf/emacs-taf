;;; etaf-ui-tree.el --- Tree and command-palette ETAF Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Hierarchical disclosure trees and modal command palettes composed from the
;; catalog's buttons, dialogs and lists.

;;; Code:

(require 'cl-lib)
(require 'etaf-ui-primitives)
(require 'etaf-ui-button)
(require 'etaf-ui-surface)
(require 'etaf-ui-table)

(defun etaf-ui--tree-items (items expanded)
  "Validate all ITEMS and return visible entries under EXPANDED keys.
Each entry carries its depth, whether it is a branch, whether it is the last
of its siblings, and the guide a line-drawing caller puts before its label."
  (let ((seen (make-hash-table :test #'equal)))
    (cl-labels
        ((walk (nodes depth visible guide)
           (etaf-check-prop :items nodes (proper-list-p nodes)
                            "a list of tree items" 'etaf-ui-tree)
           (let ((entries nil)
                 (index 0)
                 (count (length nodes)))
             (dolist (item nodes (nreverse entries))
               (etaf-check-prop
                :items item
                (and (proper-list-p item) (zerop (% (length item) 2))
                     (plist-get item :key)
                     (let ((key (plist-get item :key)))
                       (or (symbolp key) (stringp key) (numberp key)))
                     (stringp (plist-get item :label))
                     (not (string-empty-p (plist-get item :label)))
                     (not (gethash (plist-get item :key) seen)))
                "items with globally unique scalar keys and nonempty labels"
                'etaf-ui-tree)
               (let* ((key (plist-get item :key))
                      (children (plist-get item :children))
                      (last (= index (1- count))))
                 (setq index (1+ index))
                 (puthash key t seen)
                 (when visible
                   (push (list :key key :label (plist-get item :label)
                               :depth depth :branch (and children t)
                               :last last :guide guide)
                         entries))
                 (dolist (child (walk children (1+ depth)
                                      (and visible (member key expanded))
                                      (concat guide (if last "   " "│  "))))
                   (push child entries)))))))
      (walk items 0 t ""))))

(defun etaf-ui--tree-entry-view (entry expanded lines on-toggle on-select)
  "Render one flattened tree ENTRY under EXPANDED keys and LINES mode."
  (let* ((key (plist-get entry :key))
         (label (plist-get entry :label))
         (branch (plist-get entry :branch))
         (open (member key expanded))
         (guide (plist-get entry :guide))
         (prefix (if lines
                     (concat guide (if (plist-get entry :last) "└─ " "├─ "))
                   (make-string (* 2 (plist-get entry :depth)) ?\s)))
         (caption (concat prefix
                          (cond
                           (lines label)
                           (branch (etaf-ui--disclosure-label
                                    label (if open 'chevron-down 'chevron-right) t))
                           (t (concat "  " label)))))
         (toggle (lambda ()
                   (when on-toggle
                     (funcall on-toggle
                              (if open (delete key (copy-sequence expanded))
                                (cons key (copy-sequence expanded))))))))
    (if (and lines (null on-toggle) (null on-select))
        (etaf-view (etaf-ui-label :text caption :variant 'default))
      (etaf-view
       (etaf-ui-button
        :label caption :variant 'ghost :aria-selected (and open t)
        :aria-label label
        :aria-expanded (and branch (if open t 'false))
        ;; Right opens and left closes a branch in place.
        :on-direction
        (when (and branch on-toggle)
          (lambda (direction)
            (pcase direction
              ('right (if open 'release (funcall toggle) 'handled))
              ('left (if open (progn (funcall toggle) 'handled) 'release))
              (_ 'release))))
        :on-press
        (lambda ()
          (if branch
              (funcall toggle)
            (when on-select (funcall on-select key)))))))))

(etaf-define-component etaf-ui-tree
    (&key items expanded on-toggle on-select lines)
  "Render a controlled TREE with nested :children item plists.
EXPANDED is a caller-owned list of open keys; callbacks receive a key or the
next expanded key list.  LINES draws box-drawing guides instead of disclosure
arrows; a tree without callbacks is static and draws plain labels, so a
document can show a directory without adding tab stops."
  :validate
  (progn
    (etaf-check-prop :items items (and (proper-list-p items) items)
                     "a nonempty list of tree items" 'etaf-ui-tree)
    (etaf-check-prop :on-toggle on-toggle (or (null on-toggle) (functionp on-toggle))
                     "a function or nil" 'etaf-ui-tree)
    (etaf-check-prop :on-select on-select (or (null on-select) (functionp on-select))
                     "a function or nil" 'etaf-ui-tree)
    (etaf-check-prop :lines lines (or (null lines) (eq lines t))
                     "a boolean" 'etaf-ui-tree))
  :render
  (let* ((expanded (etaf-ui--reactive-value expanded))
         (_ (etaf-check-prop :expanded expanded (proper-list-p expanded)
                             "a list of expanded keys" 'etaf-ui-tree))
         (flat (etaf-ui--tree-items items expanded)))
    (etaf-view
     (column :class "etaf-tree"
             :focus-group (unless (and lines (null on-toggle)) 'vertical)
       (expr
        (mapcar (lambda (entry)
                  (etaf-ui--tree-entry-view
                   entry expanded lines on-toggle on-select))
                flat)))))
  :styles
  (("&" :width stretch :item-gap (lh 0))))

(etaf-define-component etaf-ui-command-palette
    (&key open (title "Command palette") items on-select on-close)
  "Render a controlled COMMAND-PALETTE from LIST ITEMS in a modal Dialog."
  :validate
  (etaf-check-prop :on-close on-close (functionp on-close)
                   "a function" 'etaf-ui-command-palette)
  :render
  (when (etaf-ui--reactive-value open)
    (etaf-node 'etaf-ui-dialog
               (list :open open :title title :on-close on-close :width '(ch 56))
               (list (etaf-node 'etaf-ui-list
                                (list :items items :on-select on-select) nil)))))

(provide 'etaf-ui-tree)
;;; etaf-ui-tree.el ends here
