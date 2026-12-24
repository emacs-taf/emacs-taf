;;; etaf-doc-catalog.el --- Unified standard container & living-doc catalog -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Single-call installer (`etaf-doc-install-standard-catalog') registering the
;; shared container, visualization, comparison and Emacs living-document widget
;; catalog shared between `etaf-md' and `etaf-org' onto an `etaf-doc-registry'.

;;; Code:

(require 'etaf-doc-registry)
(require 'etaf-doc-catalog-base)
(require 'etaf-doc-catalog-containers)
(require 'etaf-doc-catalog-widgets)

(defconst etaf-doc-standard-catalog-types
  '(box card columns
    note tip important warning caution info danger
    details
    left center right justify
    window panel form log statusbar
    steps timeline stats field file-tree chat
    tabs code-tabs tab-panel accordion swiper code-tree
    home-box link-card image-card qrcode
    chart progress keymap breadcrumb diff pros-cons demo
    include code-ref symbol project-tree git-log git-diff run)
  "Ordered list of standard shared container and living-doc widget schemas.")

(defun etaf-doc-install-standard-catalog (registry &rest hooks)
  "Install all standard shared container and widget schemas into REGISTRY.
HOOKS is an optional keyword plist configuring format-specific adapters:
  `:dialect'             `markdown' (default) or `org'
  `:include-child-nodes' when non-nil, also register `col', `step', `event',
                         `stat' and `collapse' as standalone block schemas
  `:ctx-fn'              `(fn ENV) -> etaf-doc-ctx'
  `:render-children'     `(fn NODES) -> View'
  `:inline-text'         `(fn NODE) -> STRING'
  `:asset-data'          `(fn ENV CTX KIND) -> PLIST'
  `:typeset-view'        `(fn KIND PATH ENV) -> View'
plus fine-grained overrides (`:list-items-fn', `:log-rows-fn',
`:block-children-fn', `:file-tree-fn', `:open-rel-file-fn', `:chat-items-fn',
`:tab-label-fn', `:code-tab-body-fn', `:swiper-slide-fn',
`:code-tree-files-fn', `:cta-fn', `:image-card-fn', `:qrcode-fn',
`:chart-series-fn', `:diff-lines-fn', `:demo-source-fn', `:run-spec-fn').
Return REGISTRY."
  (let ((dialect (plist-get hooks :dialect)))
    (etaf-doc-catalog--install-containers registry hooks dialect)
    (etaf-doc-catalog--install-widgets registry hooks dialect)
    (when (plist-get hooks :include-child-nodes)
      (etaf-doc-catalog--install-child-nodes registry hooks))
    registry))

(provide 'etaf-doc-catalog)
;;; etaf-doc-catalog.el ends here
