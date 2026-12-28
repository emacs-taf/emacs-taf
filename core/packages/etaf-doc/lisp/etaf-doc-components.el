;;; etaf-doc-components.el --- MDX-style widget registry & headless fallbacks -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Optional MDX-style widget component registry (`etaf-doc-widget-components',
;; `etaf-doc-register-widget-component') enabling UI libraries or applications
;; to plug in styled renderers for interactive document directives while
;; keeping `etaf-doc' 100% independent of `etaf-ui' via clean headless `etaf'
;; fallbacks.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-theme)

(defvar etaf-doc-widget-components nil
  "Alist mapping symbolic widget component names to custom renderers.
Each entry is `(NAME . RENDERER)' where NAME is a directive component symbol
such as `tabs', `edge-tabs', `accordion', `steps', `timeline', `card',
`edge-panel', `underline-field', `log', `status-bar', `window-chrome',
`braille-chart', `divider', `stat' or `icon'.
RENDERER is either a function `(PROPS CHILDREN CTX)' returning an ETAF View
(or nil to fall back to the built-in headless renderer), or a symbol naming
an `etaf-define-component' instantiated with PROPS and CHILDREN.
Per-render `:components' alists on `etaf-doc-ctx' or Markdown ENV override
this global table.")

(defun etaf-doc-register-widget-component (name renderer)
  "Register RENDERER for document widget component NAME.
NAME is a symbolic widget name such as `tabs', `edge-tabs', `accordion',
`steps', `timeline', `card', `edge-panel', `underline-field', `log',
`status-bar', `window-chrome', `braille-chart', `divider', `stat' or `icon'.
RENDERER is a function `(PROPS CHILDREN CTX)' returning a View (or nil for
headless fallback), an `etaf-define-component' symbol, or nil to unregister
NAME and restore the built-in headless renderer.  Return NAME."
  (unless (and (symbolp name) (not (keywordp name)) name)
    (error "Invalid widget component name: %S" name))
  (unless (or (null renderer) (functionp renderer) (symbolp renderer))
    (error "Widget component renderer must be a function, symbol, or nil: %S"
           renderer))
  (setq etaf-doc-widget-components
        (assq-delete-all name etaf-doc-widget-components))
  (when renderer
    (push (cons name renderer) etaf-doc-widget-components))
  name)

(defun etaf-doc-components--lookup (name ctx components)
  "Return registered renderer for NAME from COMPONENTS, CTX or global table."
  (let ((local (or components
                   (and (consp ctx) (keywordp (car ctx))
                        (plist-get ctx :components)))))
    (or (and local (cdr (assq name local)))
        (cdr (assq name etaf-doc-widget-components)))))

(defun etaf-doc-components-render (name props &optional children ctx components)
  "Render widget component NAME through registered override, or return nil.
Checks COMPONENTS, plist CTX `:components', then `etaf-doc-widget-components'.
Functions are called with `(PROPS CHILDREN CTX)'; component symbols construct
`(etaf-node RENDERER PROPS CHILDREN)'."
  (when-let* ((renderer (etaf-doc-components--lookup name ctx components)))
    (cond
     ((functionp renderer)
      (funcall renderer props children ctx))
     ((symbolp renderer)
      (etaf-node renderer props children))
     (t nil))))

;;; ---------------------------------------------------------------------------
;;; Built-in Unicode icon fallback & divider primitive
;;; ---------------------------------------------------------------------------

(defconst etaf-doc-components--icon-glyphs
  '((play . "▶") (pause . "❚❚") (next . "⏭") (previous . "⏮")
    (repeat . "↻") (repeat-one . "↻") (shuffle . "⇄")
    (heart . "♡") (heart-filled . "♥")
    (volume . "♪") (volume-mute . "×") (volume-low . "♪") (volume-high . "♪")
    (search . "⌕") (refresh . "↻") (close . "✕") (plus . "+") (minus . "−")
    (queue . "▤") (lyrics . "¶") (list . "▤") (music . "♫") (settings . "⚙")
    (chevron-up . "⌃") (chevron-down . "⌄") (chevron-left . "‹")
    (chevron-right . "›") (check . "✓") (account . "☺") (loading . "…")
    (more . "…") (download . "↓") (star . "☆") (radio . "◉") (disc . "◎")
    (chart . "▥") (mic . "◍") (clock . "◷") (send . "→") (reply . "←")
    (users . "▤") (at . "@") (dot . "•") (smile . "☺") (image . "▣")
    (video . "▶") (file . "▥") (paperclip . "&") (info . "i") (menu . "≡")
    (more-vertical . "⋮") (eye . "◉") (pin . "◈") (bell-off . "×")
    (megaphone . "▸") (sidebar . "▯") (checkbox . "□") (checkbox-checked . "■")
    (checkbox-crossed . "☒") (checkbox-dashed . "⊟")
    (tile-filled . "▪") (tile-outline . "▫") (expand . "⤢") (compress . "⤡")
    (zoom-in . "⊕") (zoom-out . "⊖") (step-back . "⏮") (step-forward . "⏭")
    (external-link . "↗") (warning . "⚠") (danger . "⊘") (error . "⊘")
    (tip . "✔") (note . "i"))
  "Zero-dependency Unicode glyph table for headless inline icons.")

(defun etaf-doc-components-icon-text (name &optional ctx components)
  "Return printable glyph string for icon NAME via registry or Unicode table."
  (let* ((raw-str (and (stringp name) (not (string-empty-p name)) (downcase name)))
         (sym (cond ((and name (symbolp name)) name)
                    (raw-str (intern-soft raw-str))
                    (t nil)))
         (renderer (and (or sym raw-str)
                        (etaf-doc-components--lookup 'icon ctx components)))
         (custom (when (functionp renderer)
                   (funcall renderer (list :name (or sym raw-str)) nil ctx))))
    (cond
     ((stringp custom) custom)
     ((and (consp custom) (stringp (car custom))) (car custom))
     ((and (null sym) (null raw-str)) "")
     ((and sym (cdr (assq sym etaf-doc-components--icon-glyphs))))
     (t (format "[%s]" (if sym (symbol-name sym) raw-str))))))

(defun etaf-doc-components--palette-val (palette key fallback)
  "Look up KEY in PALETTE (alist or plist), returning FALLBACK when absent."
  (etaf-doc-theme-color palette key fallback))

(defun etaf-doc-components-divider (&optional label env)
  "Return a horizontal divider View, checking `divider' registry first."
  (or (etaf-doc-components-render
       'divider (list :orientation 'horizontal :label label) nil env)
      (let* ((palette (and (consp env) (keywordp (car env))
                           (plist-get env :palette)))
             (border (or (etaf-doc-components--palette-val palette :border nil)
                         (etaf-theme-token :ui-border "#d1d9e0")))
             (muted (or (etaf-doc-components--palette-val palette :muted nil)
                        (etaf-theme-token :ui-muted-fg "#687386")))
             (rule (list '(px 1) 'solid border)))
        (if (and (stringp label) (not (string-empty-p label)))
            (etaf-node
             'flex (list :width 'stretch :align-items 'center :column-gap '(ch 1))
             (list
              (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0) :min-width '(px 0)
                                    :height '(lh 1) :border-bottom rule)
                         nil)
              (etaf-node 'text (list :color muted) (list label))
              (etaf-node 'box (list :flex-grow 1 :flex-basis '(px 0) :min-width '(px 0)
                                    :height '(lh 1) :border-bottom rule)
                         nil)))
          (etaf-node 'box (list :width 'stretch :height '(lh 1)
                                :border-bottom rule)
                     nil)))))

;;; ---------------------------------------------------------------------------
;;; Shared headless accordion fallback (used by both details & accordion nodes)
;;; ---------------------------------------------------------------------------

(defun etaf-doc-components--accordion-item (item index total open multiple
                                                 on-toggle colors hover-p)
  "Return list of header (and optional body) Views for accordion ITEM."
  (let* ((key (plist-get item :key))
         (expanded (and (member key open) t))
         (last (= index (1- total)))
         (label (or (plist-get item :label) ""))
         (content (plist-get item :content))
         (ref (plist-get item :ref))
         (body-view (when expanded
                      (cond
                       ((functionp content) (funcall content))
                       ((and (stringp content) (not (string-blank-p content)))
                        (etaf-node 'text (list :color (plist-get colors :fg))
                                   (list content))))))
         (has-body (and expanded body-view
                        (not (and (stringp body-view)
                                  (string-blank-p body-view)))))
         (line (plist-get colors :line))
         (hover (and hover-p (plist-get colors :hover)))
         (next-open (if expanded
                        (delete key (copy-sequence open))
                      (if multiple
                          (cons key (copy-sequence open))
                        (list key)))))
    (delq
     nil
     (list
      (etaf-node
       'box
       (append
        (list :width 'stretch
              :background-color (plist-get colors :header-bg)
              :padding '((lh 0) (ch 2))
              :border-bottom (when (or has-body (not last)) line)
              :role 'button :tab-index 0 :pointer 'hand
              :aria-label label
              :aria-expanded (if expanded t 'false)
              :on-press (lambda ()
                          (when (functionp on-toggle)
                            (funcall on-toggle next-open))))
        (when ref (list :ref ref))
        (when hover (list :hover-style (list :background-color hover))))
       (list (etaf-node 'text
                        (list :color (plist-get colors :fg) :font-weight 'bold)
                        (list (concat (if expanded "▾ " "▸ ") label)))))
      (when has-body
        (etaf-node
         'box
         (append
          (list :width 'stretch
                :padding '((lh 1) (ch 2))
                :border-bottom (unless last line))
          (when ref (list :ref (intern (format "%s-body" ref)))))
         (list body-view)))))))

(defun etaf-doc-components-accordion-fallback (props palette hover-p)
  "Render headless `accordion' View from PROPS using PALETTE and HOVER-P."
  (let* ((items (plist-get props :items))
         (open (plist-get props :open))
         (multiple (plist-get props :multiple))
         (on-toggle (plist-get props :on-toggle))
         (border (etaf-doc-components--palette-val palette :border "#d1d9e0"))
         (line (list '(px 1) 'solid border))
         (colors (list :fg (etaf-doc-components--palette-val
                            palette :ink
                            (etaf-doc-components--palette-val palette :fg "#1f2328"))
                       :header-bg (etaf-doc-components--palette-val palette :panel nil)
                       :hover (etaf-doc-components--palette-val
                               palette :panel2
                               (etaf-doc-components--palette-val palette :panel nil))
                       :line line))
         (total (length items)))
    (etaf-node
     'column
     (list :width 'stretch :item-gap '(lh 0) :border line :overflow 'hidden)
     (cl-loop for item in items
              for idx from 0
              append (etaf-doc-components--accordion-item
                      item idx total open multiple on-toggle colors hover-p)))))

(provide 'etaf-doc-components)
;;; etaf-doc-components.el ends here
