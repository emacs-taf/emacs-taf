;;; etaf-doc-ctx.el --- Shared container/widget rendering context for etaf-doc -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Defines `etaf-doc-ctx', the lightweight adapter struct bridging document
;; applications (`etaf-md', `etaf-org') to shared `etaf-doc' container and
;; living-document widget renderers without coupling `etaf-doc' to any app's
;; session or AST structs.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-doc-theme)
(require 'etaf-doc-components)
(require 'etaf-doc-span)
(require 'etaf-doc-widgets)

(cl-defstruct (etaf-doc-ctx (:constructor etaf-doc-ctx-create)
                            (:copier etaf-doc-ctx--copy))
  "Adapter context passed to shared `etaf-doc' node and widget renderers."
  palette
  (hover-p t)
  mono-family
  components
  node
  type
  identity
  width
  attr-fn
  children-fn
  content-fn
  render-fn
  child-view-fn
  paint-node-fn
  narrow-fn
  for-node-fn
  available-width-fn
  state-get-fn
  state-set-fn
  follow-link-fn
  code-view-fn
  code-runs-fn
  open-file-fn
  open-symbol-fn
  run-command-fn
  hairline-fn
  surface-fn
  accent-fn
  stamp-attr-fn)

(defun etaf-doc-ctx-make (&rest args)
  "Construct an `etaf-doc-ctx' adapter from keyword ARGS."
  (apply #'etaf-doc-ctx-create args))

;;; ---------------------------------------------------------------------------
;;; Color, theme & geometry helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-ctx--palette-get (palette key)
  "Return KEY's value from PALETTE (alist or dual-theme plist)."
  (etaf-doc-theme-color palette key))

(defun etaf-doc-ctx-color (ctx key &optional fallback)
  "Return semantic color KEY from CTX's palette, or FALLBACK."
  (let ((palette (etaf-doc-ctx-palette ctx)))
    (or (etaf-doc-ctx--palette-get palette key) fallback)))

(defun etaf-doc-ctx-ink (ctx)
  "Return primary ink color for CTX."
  (or (etaf-doc-ctx-color ctx :ink)
      (etaf-doc-ctx-color ctx :fg)
      "#1f2328"))

(defun etaf-doc-ctx-muted (ctx)
  "Return muted ink color for CTX."
  (or (etaf-doc-ctx-color ctx :muted) "#9198a1"))

(defun etaf-doc-ctx-faint (ctx)
  "Return faint ink color for CTX, falling back to muted."
  (or (etaf-doc-ctx-color ctx :faint) (etaf-doc-ctx-muted ctx)))

(defun etaf-doc-ctx-mono (ctx)
  "Return monospace font family configured on CTX, palette, or active Theme."
  (let ((family (or (etaf-doc-ctx-mono-family ctx)
                    (etaf-doc-ctx-color ctx :font-mono)
                    (etaf-theme-value :font-mono nil))))
    (and (stringp family) (not (string-empty-p family)) family)))

(defun etaf-doc-ctx-surface (ctx word)
  "Return surface color for semantic WORD in CTX, or nil for `none'."
  (if-let* ((fn (etaf-doc-ctx-surface-fn ctx)))
      (funcall fn ctx word)
    (let ((sym (if (symbolp word)
                   word
                 (intern-soft (downcase (format "%s" word))))))
      (pcase sym
        ('none nil)
        ('page (etaf-doc-ctx-color ctx :bg))
        ('raised (or (etaf-doc-ctx-color ctx :panel)
                     (etaf-doc-ctx-color ctx :panel2)))
        ('sunken (or (etaf-doc-ctx-color ctx :sunken)
                     (etaf-doc-ctx-color ctx :panel2)
                     (etaf-doc-ctx-color ctx :panel)))
        ('quote (etaf-doc-ctx-color ctx :quote-bg))
        ('table-header (etaf-doc-ctx-color ctx :table-header))
        ('table-stripe (etaf-doc-ctx-color ctx :table-stripe))
        (_ nil)))))

(defun etaf-doc-ctx-accent (ctx word &optional soft)
  "Return accent foreground (or SOFT background) color for WORD in CTX."
  (if-let* ((fn (etaf-doc-ctx-accent-fn ctx)))
      (funcall fn ctx word soft)
    (let ((sym (if (symbolp word)
                   word
                 (intern-soft (downcase (format "%s" word))))))
      (if soft
          (pcase sym
            ('primary (etaf-doc-ctx-color ctx :accent-soft))
            ('info (or (etaf-doc-ctx-color ctx :info-soft)
                       (etaf-doc-ctx-color ctx :accent-soft)))
            ('success (etaf-doc-ctx-color ctx :ok-soft))
            ('warning (etaf-doc-ctx-color ctx :warn-soft))
            ('danger (etaf-doc-ctx-color ctx :danger-soft))
            ('important (etaf-doc-ctx-color ctx :important-soft))
            (_ (etaf-doc-ctx-color ctx :panel)))
        (pcase sym
          ('neutral (etaf-doc-ctx-muted ctx))
          ('primary (etaf-doc-ctx-color ctx :accent "#4493f8"))
          ('info (or (etaf-doc-ctx-color ctx :info)
                     (etaf-doc-ctx-color ctx :accent "#4493f8")))
          ('success (etaf-doc-ctx-color ctx :ok "#2da44e"))
          ('warning (etaf-doc-ctx-color ctx :warn "#bf8700"))
          ('danger (etaf-doc-ctx-color ctx :danger "#cf222e"))
          ('important (etaf-doc-ctx-color ctx :important "#8250df"))
          (_ (etaf-doc-ctx-ink ctx)))))))

(defun etaf-doc-ctx-hairline (ctx)
  "Return a 1px solid hairline border spec for CTX."
  (if-let* ((fn (etaf-doc-ctx-hairline-fn ctx)))
      (funcall fn ctx)
    (list '(px 1) 'solid (etaf-doc-ctx-color ctx :border "#d1d9e0"))))

(defun etaf-doc-ctx-hover-fill (ctx &optional variant)
  "Return a theme-derived hover fill for unselected leaf controls, or nil."
  (when (etaf-doc-ctx-hover-p ctx)
    (pcase variant
      ('soft (or (etaf-doc-ctx-color ctx :panel2)
                 (etaf-doc-ctx-color ctx :panel)))
      (_ (or (etaf-doc-ctx-color ctx :accent-soft)
             (etaf-doc-ctx-color ctx :panel2))))))

(defun etaf-doc-ctx-leaf-button (ctx label on-press &rest opts)
  "Return a single-face interactive leaf button styled from CTX."
  (apply #'etaf-doc-widget-leaf-button
         (etaf-doc-ctx-palette ctx) label on-press
         :hover (etaf-doc-ctx-hover-p ctx)
         opts))

(defun etaf-doc-ctx-pill (ctx label active-p on-press &optional help)
  "Return a compact toggle pill styled from CTX."
  (etaf-doc-widget-pill (etaf-doc-ctx-palette ctx) label active-p on-press help
                        (etaf-doc-ctx-hover-p ctx)))

(defun etaf-doc-ctx-component (ctx name props &optional children)
  "Render registered widget component NAME for CTX, or nil for fallback."
  (etaf-doc-components-render
   name props children ctx (etaf-doc-ctx-components ctx)))

;;; ---------------------------------------------------------------------------
;;; Node & state dispatch helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-ctx-attr (ctx key &optional child)
  "Read attribute KEY on CHILD (or CTX's own node)."
  (when-let* ((fn (etaf-doc-ctx-attr-fn ctx)))
    (funcall fn key child)))

(defun etaf-doc-ctx-stamp-attr (ctx key text &optional child)
  "Return TEXT stamped with `:source-span' for attribute KEY when supported."
  (if-let* ((fn (etaf-doc-ctx-stamp-attr-fn ctx)))
      (funcall fn ctx key text child)
    text))

(defun etaf-doc-ctx-children (ctx &optional child)
  "Return children list of CHILD (or CTX's own node)."
  (when-let* ((fn (etaf-doc-ctx-children-fn ctx)))
    (funcall fn child)))

(defun etaf-doc-ctx-content (ctx)
  "Render CTX's children as one View."
  (cond
   ((etaf-doc-ctx-content-fn ctx)
    (funcall (etaf-doc-ctx-content-fn ctx) ctx))
   ((etaf-doc-ctx-render-fn ctx)
    (funcall (etaf-doc-ctx-render-fn ctx) ctx (etaf-doc-ctx-children ctx)))))

(defun etaf-doc-ctx-render (ctx nodes)
  "Render list NODES in CTX."
  (when-let* ((fn (etaf-doc-ctx-render-fn ctx)))
    (funcall fn ctx nodes)))

(defun etaf-doc-ctx-child-view (ctx child)
  "Render CHILD container's body in CTX."
  (cond
   ((etaf-doc-ctx-child-view-fn ctx)
    (funcall (etaf-doc-ctx-child-view-fn ctx) ctx child))
   ((etaf-doc-ctx-for-node-fn ctx)
    (etaf-doc-ctx-content (funcall (etaf-doc-ctx-for-node-fn ctx) ctx child nil)))
   (t
    (etaf-doc-ctx-render ctx (etaf-doc-ctx-children ctx child)))))

(defun etaf-doc-ctx-paint-node (ctx node)
  "Paint a single child NODE in CTX."
  (if-let* ((fn (etaf-doc-ctx-paint-node-fn ctx)))
      (funcall fn ctx node)
    (etaf-doc-ctx-render ctx (list node))))

(defun etaf-doc-ctx-available-width (ctx)
  "Return available horizontal column count for CTX."
  (cond
   ((etaf-doc-ctx-available-width-fn ctx)
    (max 8 (or (funcall (etaf-doc-ctx-available-width-fn ctx) ctx) 88)))
   ((integerp (etaf-doc-ctx-width ctx))
    (max 8 (etaf-doc-ctx-width ctx)))
   (t 88)))

(defun etaf-doc-ctx-narrow (ctx adjust-or-width)
  "Return copy of CTX narrowed by ADJUST-OR-WIDTH (integer width or fn)."
  (if-let* ((fn (etaf-doc-ctx-narrow-fn ctx)))
      (funcall fn ctx adjust-or-width)
    (let* ((copy (etaf-doc-ctx--copy ctx))
           (avail (etaf-doc-ctx-available-width ctx))
           (next (if (functionp adjust-or-width)
                     (funcall adjust-or-width avail)
                   adjust-or-width)))
      (setf (etaf-doc-ctx-width copy) (max 1 next)
            (etaf-doc-ctx-available-width-fn copy) nil)
      copy)))

(defun etaf-doc-ctx-narrow-by (ctx inset &optional declared-width)
  "Return CTX narrowed by INSET cells, clamping to DECLARED-WIDTH if given."
  (etaf-doc-ctx-narrow
   ctx
   (lambda (available)
     (let ((outer (if (consp declared-width)
                      (min available
                           (max 1 (etaf-doc-ctx-length-columns
                                   declared-width available)))
                    available)))
       (max 8 (- outer inset))))))

(defun etaf-doc-ctx-for-node (ctx child &optional width)
  "Return CTX scoped to CHILD with optional explicit WIDTH."
  (if-let* ((fn (etaf-doc-ctx-for-node-fn ctx)))
      (funcall fn ctx child width)
    (let ((copy (if width (etaf-doc-ctx-narrow ctx width) (etaf-doc-ctx--copy ctx))))
      (setf (etaf-doc-ctx-node copy) child)
      copy)))

(defun etaf-doc-ctx-state (ctx key &optional default)
  "Read per-block interactive state KEY from CTX, or DEFAULT."
  (if-let* ((fn (etaf-doc-ctx-state-get-fn ctx)))
      (funcall fn key default)
    default))

(defun etaf-doc-ctx-set-state (ctx key value)
  "Store VALUE under KEY in CTX's per-block interactive state."
  (when-let* ((fn (etaf-doc-ctx-state-set-fn ctx)))
    (funcall fn key value))
  value)

(defun etaf-doc-ctx-follow-link (ctx target)
  "Follow link TARGET via CTX's callback."
  (when-let* ((fn (etaf-doc-ctx-follow-link-fn ctx)))
    (funcall fn target)))

;;; ---------------------------------------------------------------------------
;;; Shared length & unit helpers
;;; ---------------------------------------------------------------------------

(defun etaf-doc-ctx-length-columns (length available)
  "Resolve horizontal LENGTH spec to whole character cells against AVAILABLE."
  (pcase (car-safe length)
    ('ch (max 0 (round (cadr length))))
    ('% (max 0 (floor (* available (/ (float (cadr length)) 100.0)))))
    (_ 0)))

(defun etaf-doc-ctx-vertical-length (length)
  "Normalize LENGTH to vertical spacing accepted by Ebox."
  (if (memq (car-safe length) '(lh %)) length '(lh 0)))

(defun etaf-doc-ctx-border-width (length &optional default-px)
  "Convert parsed LENGTH spec into a bounded `(px N)' border width."
  (pcase (car-safe length)
    ('px (list 'px (max 1 (min 8 (round (cadr length))))))
    ('ch (list 'px (max 2 (min 8 (round (* 3 (cadr length)))))))
    (_ (list 'px (or default-px 3)))))

(defun etaf-doc-ctx-padding-spec (pad)
  "Normalize PAD into a 2-axis `((lh V) (ch H))' padding spec."
  (cond
   ((null pad) nil)
   ((and (consp pad) (consp (car pad))) pad)
   ((and (consp pad) (eq (car pad) 'ch))
    (let ((n (round (cadr pad))))
      (list (list 'lh (if (<= n 0) 0 1)) (list 'ch (max 0 n)))))
   ((and (consp pad) (eq (car pad) 'lh))
    (let ((n (max 0 (round (cadr pad)))))
      (list (list 'lh n) (list 'ch (* 2 n)))))
   ((and (consp pad) (eq (car pad) '%))
    (list '(lh 1) pad))
   (t '((lh 1) (ch 2)))))

(defun etaf-doc-ctx-chrome-inset (pad-h &optional border-cols)
  "Return horizontal cells consumed by `2 * PAD-H + BORDER-COLS' (default 2)."
  (+ (* 2 (max 0 pad-h)) (or border-cols 2)))

(provide 'etaf-doc-ctx)
;;; etaf-doc-ctx.el ends here
