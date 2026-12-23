;;; ebox-style-schema.el --- Ebox CSS property schema and validators -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Declarative property schema table, shorthand splitters/expanders, and
;; concrete value validators owned by Ebox and registered with ECSS in
;; `ebox-style.el'.

;;; Code:

(require 'cl-lib)
(require 'ebox-size)

(defconst ebox-style--border-styles
  '(none solid)
  "Valid CSS border-style keywords accepted by Ebox style parsing.")

(defconst ebox-style--property-definitions
  '((:name :color :id ebox/color :initial nil :inherits t
     :contexts (text box) :group paint :dirty-kind paint :signature paint
     :normalizer color :validator color)
    (:name :background-color :id ebox/background-color :aliases (:bgcolor)
     :initial nil :contexts (text box) :group paint :dirty-kind paint
     :signature paint :normalizer color :validator color)
    (:name :backdrop-filter :id ebox/backdrop-filter
     :initial nil :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint :validator backdrop-filter)
    (:name :opacity :id ebox/opacity
     :initial 1.0 :contexts (text box row column flex grid) :group paint
     :dirty-kind paint :signature paint :validator opacity)
    (:name :box-shadow :id ebox/box-shadow
     :initial nil :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint :validator box-shadow)
    (:name :transform :id ebox/transform
     :initial nil :contexts (text box row column flex grid) :group paint
     :dirty-kind paint :signature paint :validator transform)
    (:name :background-gradient :id ebox/background-gradient
     :initial nil :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint :validator background-gradient)
    (:name :font-family :id ebox/font-family :initial nil :inherits t
     :contexts (text box) :group typography :dirty-kind geometry :signature layout
     :validator font-family)
    (:name :font-size :id ebox/font-size
     :initial nil :inherits t :contexts (text box) :group typography
     :dirty-kind geometry :signature layout :validator font-size)
    (:name :font-weight :id ebox/font-weight :initial normal :inherits t
     :contexts (text box) :group typography :dirty-kind geometry :signature layout
     :validator font-weight)
    (:name :font-style :id ebox/font-style :aliases (:font-slant)
     :initial normal :inherits t
     :contexts (text box) :group typography :dirty-kind geometry :signature layout
     :validator font-style)
    (:name :text-decoration-line :id ebox/text-decoration-line :initial none
     :contexts (text box) :group paint :dirty-kind paint :signature paint
     :validator text-decoration-line)
    (:name :text-decoration-color :id ebox/text-decoration-color
     :initial currentColor :contexts (text box) :group paint :dirty-kind paint
     :signature paint :normalizer color :validator color)
    (:name :text-decoration-style :id ebox/text-decoration-style :initial solid
     :contexts (text box) :group paint :dirty-kind paint :signature paint
     :validator text-decoration-style)
    (:name :box-sizing :id ebox/box-sizing :initial border-box
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout)
    (:name :position :id ebox/position :initial static
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout :validator position
     :runtime-default t)
    (:name :left :id ebox/left :initial (px 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis inline :validator signed-size :runtime-default t)
    (:name :top :id ebox/top :initial (lh 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis block :validator signed-size :runtime-default t)
    (:name :z-index :id ebox/z-index :initial 0
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout :validator integer
     :runtime-default t)
    (:name :layer :id ebox/layer :initial local
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout :validator layer
     :runtime-default t)
    (:name :anchor :id ebox/anchor :initial nil
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout :validator anchor
     :runtime-default t)
    (:name :placement :id ebox/placement :initial bottom-start
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout :validator placement
     :runtime-default t)
    (:name :width :id ebox/width :initial auto
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator horizontal-size)
    (:name :min-width :id ebox/min-width :initial auto
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator min-horizontal-size)
    (:name :max-width :id ebox/max-width :initial none
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator max-horizontal-size)
    (:name :height :id ebox/height :initial auto
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block :validator vertical-size)
    (:name :min-height :id ebox/min-height :initial auto
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block :validator min-vertical-size)
    (:name :max-height :id ebox/max-height :initial none
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block :validator max-vertical-size)
    (:name :padding-top :id ebox/padding-top :initial (lh 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block-padding :validator nonnegative-size)
    (:name :padding-right :id ebox/padding-right :initial (px 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :padding-bottom :id ebox/padding-bottom :initial (lh 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block-padding :validator nonnegative-size)
    (:name :padding-left :id ebox/padding-left :initial (px 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :padding-block-start :id ebox/padding-block-start :initial (lh 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis block-padding :validator nonnegative-size)
    (:name :padding-inline-end :id ebox/padding-inline-end :initial (px 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :padding-block-end :id ebox/padding-block-end :initial (lh 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis block-padding :validator nonnegative-size)
    (:name :padding-inline-start :id ebox/padding-inline-start :initial (px 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :margin-top :id ebox/margin-top :initial (lh 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block :validator nonnegative-size)
    (:name :margin-right :id ebox/margin-right :initial (px 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :margin-bottom :id ebox/margin-bottom :initial (lh 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis block :validator nonnegative-size)
    (:name :margin-left :id ebox/margin-left :initial (px 0)
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :margin-block-start :id ebox/margin-block-start :initial (lh 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis block :validator nonnegative-size)
    (:name :margin-inline-end :id ebox/margin-inline-end :initial (px 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :margin-block-end :id ebox/margin-block-end :initial (lh 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis block :validator nonnegative-size)
    (:name :margin-inline-start :id ebox/margin-inline-start :initial (px 0)
     :contexts (box row column flex grid) :group geometry
     :dirty-kind geometry :signature layout
     :size-axis inline :validator nonnegative-size)
    (:name :border-top-width :id ebox/border-top-width
     :initial (px 0) :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis stroke :validator border-width)
    (:name :border-right-width :id ebox/border-right-width
     :initial (px 0) :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis stroke :validator border-width)
    (:name :border-bottom-width :id ebox/border-bottom-width
     :initial (px 0) :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis stroke :validator border-width)
    (:name :border-left-width :id ebox/border-left-width
     :initial (px 0) :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis stroke :validator border-width)
    (:name :border-top-style :id ebox/border-top-style :initial none
     :contexts (box row column flex grid) :group structure
     :dirty-kind structure :signature layout :validator border-style)
    (:name :border-right-style :id ebox/border-right-style :initial none
     :contexts (box row column flex grid) :group structure
     :dirty-kind structure :signature layout :validator border-style)
    (:name :border-bottom-style :id ebox/border-bottom-style :initial none
     :contexts (box row column flex grid) :group structure
     :dirty-kind structure :signature layout :validator border-style)
    (:name :border-left-style :id ebox/border-left-style :initial none
     :contexts (box row column flex grid) :group structure
     :dirty-kind structure :signature layout :validator border-style)
    (:name :border-top-color :id ebox/border-top-color :initial currentColor
     :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint
     :normalizer color :validator color)
    (:name :border-right-color :id ebox/border-right-color :initial currentColor
     :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint
     :normalizer color :validator color)
    (:name :border-bottom-color :id ebox/border-bottom-color
     :initial currentColor :contexts (box row column flex grid)
     :group paint :dirty-kind paint :signature paint
     :normalizer color :validator color)
    (:name :border-left-color :id ebox/border-left-color :initial currentColor
     :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint
     :normalizer color :validator color)
    (:name :border-radius :id ebox/border-radius :initial (px 0)
     :contexts (box row column flex grid) :group paint
     :dirty-kind paint :signature paint
     :size-axis inline :validator nonnegative-size)
    (:name :text-align :id ebox/text-align :initial left :inherits t
     :contexts (box)
     :author-contexts (box)
     :group geometry :dirty-kind geometry :signature layout)
    (:name :overflow :id ebox/overflow :initial scroll
     :contexts (box row column flex grid) :group structure
     :dirty-kind geometry :signature layout
     :impacts (geometry paint) :projections (layout paint))
    (:name :scroll-anchor :id ebox/scroll-anchor :initial start
     :contexts (box row column flex grid) :group structure
     :dirty-kind geometry :signature layout
     :validator scroll-anchor)
    (:name :wrap-mode :id ebox/wrap-mode :initial word :inherits t
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout
     :validator wrap-mode)
    ;; `ebox/visibility' stays non-inherited in ECSS so `ebox-cs-hidden'
    ;; propagates derived hidden state through `ebox--inheritance-key';
    ;; toggling visibility changes that key and restyles descendants so
    ;; paint and focus checks read `ebox-cs-hidden' directly.
    (:name :visibility :id ebox/visibility :initial visible
     :contexts (box row column flex grid)
     :group paint :dirty-kind paint :signature paint)
    (:name :outer :id ebox/outer :initial block
     :contexts (box row column flex grid)
     :group structure :dirty-kind structure :signature structure
     :validator outer :impacts (structure geometry)
     :projections (structure layout))
    (:name :item-gap :id ebox/item-gap :initial (px 0) :contexts (row column)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis main :validator nonnegative-size)
    (:name :cross-align :id ebox/cross-align :initial stretch
     :contexts (row column) :group geometry :dirty-kind geometry
     :signature layout :validator cross-align)
    (:name :flex-direction :id ebox/flex-direction :initial row
     :contexts (flex) :group geometry :dirty-kind geometry :signature layout
     :validator flex-direction)
    (:name :flex-wrap :id ebox/flex-wrap :initial nowrap :contexts (flex)
     :group geometry :dirty-kind geometry :signature layout
     :validator flex-wrap)
    (:name :justify-content :id ebox/justify-content :initial flex-start
     :contexts (flex grid) :group geometry :dirty-kind geometry
     :signature layout :validator justify-content)
    (:name :align-items :id ebox/align-items :initial stretch
     :contexts (flex grid) :group geometry :dirty-kind geometry
     :signature layout :validator align-items)
    (:name :align-content :id ebox/align-content :initial stretch
     :contexts (flex grid) :group geometry :dirty-kind geometry
     :signature layout :validator align-content)
    (:name :justify-items :id ebox/justify-items :initial stretch
     :contexts (grid) :group geometry :dirty-kind geometry :signature layout
     :validator justify-items)
    (:name :row-gap :id ebox/row-gap :initial (lh 0)
     :contexts (flex grid) :group geometry :dirty-kind geometry :signature layout
     :size-axis block :validator nonnegative-size)
    (:name :column-gap :id ebox/column-gap
     :initial (px 0) :contexts (flex grid) :group geometry :dirty-kind geometry
     :signature layout :size-axis inline :validator nonnegative-size)
    (:name :order :id ebox/order :initial 0 :contexts (item)
     :group geometry :dirty-kind geometry :signature layout :validator order)
    (:name :flex-grow :id ebox/flex-grow :initial 0 :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :validator flex-factor)
    (:name :flex-shrink :id ebox/flex-shrink :initial 1 :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :validator flex-factor)
    (:name :flex-basis :id ebox/flex-basis :initial auto :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :size-axis length :validator preferred-size)
    (:name :align-self :id ebox/align-self :initial auto :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :validator align-self)
    (:name :justify-self :id ebox/justify-self :initial auto :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :validator justify-self)
    (:name :grid-template-columns :id ebox/grid-template-columns :initial nil
     :contexts (grid) :group geometry :dirty-kind geometry :signature layout
     :size-grammar tracks :size-axis inline :validator grid-track-list)
    (:name :grid-template-rows :id ebox/grid-template-rows :initial nil
     :contexts (grid) :group geometry :dirty-kind geometry :signature layout
     :size-grammar tracks :size-axis block :validator grid-track-list)
    (:name :grid-auto-columns :id ebox/grid-auto-columns :initial auto
     :contexts (grid) :group geometry :dirty-kind geometry :signature layout
     :size-grammar tracks :size-axis inline :validator grid-track)
    (:name :grid-auto-rows :id ebox/grid-auto-rows :initial auto
     :contexts (grid) :group geometry :dirty-kind geometry :signature layout
     :size-grammar tracks :size-axis block :validator grid-track)
    (:name :grid-auto-flow :id ebox/grid-auto-flow :initial row
     :contexts (grid) :group structure :dirty-kind structure :signature layout
     :validator grid-auto-flow)
    (:name :grid-column :id ebox/grid-column :initial auto :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :validator grid-placement)
    (:name :grid-row :id ebox/grid-row :initial auto :contexts (item)
     :group geometry :dirty-kind geometry :signature layout
     :validator grid-placement)
    (:name :grid-column-span :id ebox/grid-column-span
     :shorthand grid-column-span :validator positive-integer
     :contexts (item) :group geometry :dirty-kind geometry :signature layout)
    (:name :grid-row-span :id ebox/grid-row-span
     :shorthand grid-row-span :validator positive-integer
     :contexts (item) :group geometry :dirty-kind geometry :signature layout)
    (:name :padding :id ebox/padding :shorthand padding
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :padding-inline :id ebox/padding-inline :shorthand padding-inline
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :padding-block :id ebox/padding-block :shorthand padding-block
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :margin :id ebox/margin :shorthand margin
     :contexts (box row column flex grid)
     :impacts (geometry) :projections (layout))
    (:name :margin-inline :id ebox/margin-inline :shorthand margin-inline
     :contexts (box row column flex grid)
     :impacts (geometry) :projections (layout))
    (:name :margin-block :id ebox/margin-block :shorthand margin-block
     :contexts (box row column flex grid)
     :impacts (geometry) :projections (layout))
    (:name :border :id ebox/border :shorthand border
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :border-top :id ebox/border-top :shorthand border-top
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :border-right :id ebox/border-right :shorthand border-right
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :border-bottom :id ebox/border-bottom :shorthand border-bottom
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :border-left :id ebox/border-left :shorthand border-left
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint))
    (:name :border-top-p :id ebox/border-top-p
     :shorthand border-top-present :validator boolean
     :contexts (box row column flex grid)
     :impacts (geometry paint) :projections (layout paint)
     :group structure :dirty-kind structure :signature layout)
    (:name :border-width :id ebox/border-width :shorthand border-width
     :contexts (box row column flex grid)
     :group geometry :dirty-kind geometry :signature layout)
    (:name :border-style :id ebox/border-style :shorthand border-style
     :contexts (box row column flex grid)
     :group structure :dirty-kind structure :signature layout)
    (:name :border-color :id ebox/border-color :shorthand border-color
     :contexts (box row column flex grid)
     :group paint :dirty-kind paint :signature paint)
    (:name :gap :id ebox/gap :shorthand gap
     :contexts (flex grid)
     :group geometry :dirty-kind geometry :signature layout)
    (:name :flex-flow :id ebox/flex-flow :shorthand flex-flow
     :contexts (flex)
     :group geometry :dirty-kind geometry :signature layout)
    (:name :flex :id ebox/flex :shorthand flex
     :contexts (item)
     :group geometry :dirty-kind geometry :signature layout))
  "Canonical Ebox property schemas and public aliases.")

(define-error 'ebox-style-schema-error "Invalid Ebox style schema")

(defun ebox-style--atomic-size-form-p (value)
  "Return non-nil when VALUE denotes one size expression before validation.
Keep malformed unit and function forms intact so their target property reports
the invalid value and its allowed units instead of a shorthand arity error."
  (and (consp value)
       (memq (car value) '(px ch vw lh vh % calc min max clamp))))

(defun ebox-style--split-trbl (value)
  "Split VALUE using CSS TRBL rules into top, right, bottom, left."
  (cond
   ((null value) (list nil nil nil nil))
   ((ebox-style--atomic-size-form-p value) (make-list 4 value))
   ((atom value) (list value value value value))
   ((and (listp value) (keywordp (car value)))
    (list (plist-get value :top) (plist-get value :right)
          (plist-get value :bottom) (plist-get value :left)))
   ((listp value)
    (pcase (length value)
      (1 (list (nth 0 value) (nth 0 value) (nth 0 value) (nth 0 value)))
      (2 (list (nth 0 value) (nth 1 value) (nth 0 value) (nth 1 value)))
      (3 (list (nth 0 value) (nth 1 value) (nth 2 value) (nth 1 value)))
      (4 (list (nth 0 value) (nth 1 value) (nth 2 value) (nth 3 value)))
      (_ (error "Ebox four-side shorthand requires one to four values: %S"
                value))))
   (t (list value value value value))))

(defun ebox-style--split-pair (value)
  "Split VALUE into a start/end pair."
  (cond
   ((null value) (list nil nil))
   ((ebox-style--atomic-size-form-p value) (list value value))
   ((atom value) (list value value))
   ((listp value)
    (pcase (length value)
      (1 (list (nth 0 value) (nth 0 value)))
      (2 (list (nth 0 value) (nth 1 value)))
      (_ (error "Ebox pair shorthand requires one or two values: %S" value))))
   (t (list value value))))

(defun ebox-style--wsc-classify (item)
  "Classify border shorthand ITEM as width, style, or color."
  (cond
   ((ebox-style--atomic-size-form-p item) (cons 'width item))
   ((memq item ebox-style--border-styles) (cons 'style item))
   ((stringp item) (cons 'color item))
   (t (error "Invalid Ebox border component: %S" item))))

(defun ebox-style--split-wsc (value)
  "Split VALUE into border width, style, and color."
  (cond
   ((null value) (list nil nil nil))
   ((ebox-style--atomic-size-form-p value) (list value 'solid nil))
   ((atom value)
    (let ((classified (ebox-style--wsc-classify value)))
      (pcase (car classified)
        ('width (list (cdr classified) nil nil))
        ('style (list '(px 1) (cdr classified) nil))
        ('color (list '(px 1) 'solid (cdr classified))))))
   ((proper-list-p value)
    (let (width style color width-p style-p color-p)
      (dolist (item value)
        (let ((classified (ebox-style--wsc-classify item)))
          (pcase (car classified)
            ('width
             (when width-p (error "Duplicate Ebox border width in %S" value))
             (setq width-p t width (cdr classified)))
            ('style
             (when style-p (error "Duplicate Ebox border style in %S" value))
             (setq style-p t style (cdr classified)))
            ('color
             (when color-p (error "Duplicate Ebox border color in %S" value))
             (setq color-p t color (cdr classified))))))
      (list (or width '(px 1)) (or style 'solid) color)))
   (t (error "Ebox border must be a color or proper component list: %S"
             value))))

(defun ebox-style--parse-color (color)
  "Return a detached canonical COLOR value without consulting a frame."
  (if (stringp color) (copy-sequence color) color))

(defun ebox-style--trbl-declarations (properties value)
  "Expand VALUE across four namespaced PROPERTIES."
  (cl-loop for property in properties
           for part in (ebox-style--split-trbl value)
           append (list property part)))

(defun ebox-style--pair-declarations (properties value)
  "Expand VALUE across two namespaced PROPERTIES."
  (cl-loop for property in properties
           for part in (ebox-style--split-pair value)
           append (list property part)))

(defun ebox-style--padding-shorthand (value)
  "Expand padding VALUE to namespaced logical longhands."
  (ebox-style--trbl-declarations
   '(ebox/padding-block-start ebox/padding-inline-end
     ebox/padding-block-end ebox/padding-inline-start)
   value))

(defun ebox-style--padding-inline-shorthand (value)
  "Expand inline padding VALUE to namespaced longhands."
  (ebox-style--pair-declarations
   '(ebox/padding-inline-start ebox/padding-inline-end) value))

(defun ebox-style--padding-block-shorthand (value)
  "Expand block padding VALUE to namespaced longhands."
  (ebox-style--pair-declarations
   '(ebox/padding-block-start ebox/padding-block-end) value))

(defun ebox-style--margin-shorthand (value)
  "Expand margin VALUE to namespaced logical longhands."
  (ebox-style--trbl-declarations
   '(ebox/margin-block-start ebox/margin-inline-end
     ebox/margin-block-end ebox/margin-inline-start)
   value))

(defun ebox-style--margin-inline-shorthand (value)
  "Expand inline margin VALUE to namespaced longhands."
  (ebox-style--pair-declarations
   '(ebox/margin-inline-start ebox/margin-inline-end) value))

(defun ebox-style--margin-block-shorthand (value)
  "Expand block margin VALUE to namespaced longhands."
  (ebox-style--pair-declarations
   '(ebox/margin-block-start ebox/margin-block-end) value))

(defconst ebox-style--border-sides '(top right bottom left)
  "Physical border sides in CSS shorthand order.")

(defun ebox-style--border-side-declarations (side value)
  "Expand border VALUE for SIDE to three namespaced longhands."
  (pcase-let ((`(,width ,style ,color) (ebox-style--split-wsc value)))
    (list (intern (format "ebox/border-%s-width" side)) width
          (intern (format "ebox/border-%s-style" side)) style
          (intern (format "ebox/border-%s-color" side)) color)))

(defun ebox-style--border-shorthand (value)
  "Expand border VALUE directly to all namespaced side longhands."
  (cl-mapcan (lambda (side)
               (ebox-style--border-side-declarations side value))
             ebox-style--border-sides))

(defun ebox-style--border-top-shorthand (value)
  "Expand top border VALUE to namespaced longhands."
  (ebox-style--border-side-declarations 'top value))

(defun ebox-style--border-right-shorthand (value)
  "Expand right border VALUE to namespaced longhands."
  (ebox-style--border-side-declarations 'right value))

(defun ebox-style--border-bottom-shorthand (value)
  "Expand bottom border VALUE to namespaced longhands."
  (ebox-style--border-side-declarations 'bottom value))

(defun ebox-style--border-left-shorthand (value)
  "Expand left border VALUE to namespaced longhands."
  (ebox-style--border-side-declarations 'left value))

(defun ebox-style--border-present-declarations (side value)
  "Return canonical boolean border declarations for SIDE and VALUE."
  (unless (memq value '(nil t))
    (error "Ebox border-%s-p must be boolean: %S" side value))
  (list (intern (format "ebox/border-%s-width" side))
        (list 'px (if value 1 0))
        (intern (format "ebox/border-%s-style" side))
        (if value 'solid 'none)))

(defun ebox-style--border-top-present-shorthand (value)
  "Expand boolean top-border VALUE to canonical width and style."
  (ebox-style--border-present-declarations 'top value))

(defun ebox-style--border-component-shorthand (component value)
  "Expand border COMPONENT VALUE across all physical sides."
  (ebox-style--trbl-declarations
   (mapcar (lambda (side)
             (intern (format "ebox/border-%s-%s" side component)))
           ebox-style--border-sides)
   value))

(defun ebox-style--border-width-shorthand (value)
  "Expand border width VALUE across all physical sides."
  (ebox-style--border-component-shorthand 'width value))

(defun ebox-style--border-style-shorthand (value)
  "Expand border style VALUE across all physical sides."
  (ebox-style--border-component-shorthand 'style value))

(defun ebox-style--border-color-shorthand (value)
  "Expand border color VALUE across all physical sides."
  (ebox-style--border-component-shorthand 'color value))

(defun ebox-style--gap-shorthand (value)
  "Expand gap VALUE to row and column gaps."
  (ebox-style--pair-declarations '(ebox/row-gap ebox/column-gap) value))

(defun ebox-style--grid-column-span-shorthand (value)
  "Expand Grid column span VALUE into canonical auto placement."
  (unless (and (integerp value) (> value 0))
    (error "Ebox grid-column-span must be a positive integer: %S" value))
  (list 'ebox/grid-column (list :span value)))

(defun ebox-style--grid-row-span-shorthand (value)
  "Expand Grid row span VALUE into canonical auto placement."
  (unless (and (integerp value) (> value 0))
    (error "Ebox grid-row-span must be a positive integer: %S" value))
  (list 'ebox/grid-row (list :span value)))

(defun ebox-style--flex-flow-shorthand (value)
  "Expand flex-flow VALUE to direction and wrapping longhands."
  (unless (and (proper-list-p value) (= (length value) 2))
    (error "Ebox flex-flow requires one direction and one wrap value: %S"
           value))
  (let ((values value) direction wrap)
    (setq direction
          (cl-find-if (lambda (item)
                        (memq item '(row row-reverse column column-reverse)))
                      values)
          wrap (cl-find-if (lambda (item)
                             (memq item '(nowrap wrap wrap-reverse)))
                           values))
    (unless (and direction wrap)
      (error "Ebox flex-flow requires one direction and one wrap value: %S"
             value))
    (list 'ebox/flex-direction direction 'ebox/flex-wrap wrap)))

(defun ebox-style--flex-shorthand (value)
  "Expand flex item VALUE to grow, shrink, and basis longhands."
  (pcase value
    ((and (pred numberp) (guard (>= value 0)))
     (list 'ebox/flex-grow value 'ebox/flex-shrink 1
           'ebox/flex-basis '(% 0)))
    ('none '(ebox/flex-grow 0 ebox/flex-shrink 0 ebox/flex-basis auto))
    ('auto '(ebox/flex-grow 1 ebox/flex-shrink 1 ebox/flex-basis auto))
    ('initial '(ebox/flex-grow 0 ebox/flex-shrink 1 ebox/flex-basis auto))
    ((and (pred proper-list-p) (guard (= (length value) 3)))
     (list 'ebox/flex-grow (nth 0 value)
           'ebox/flex-shrink (nth 1 value)
           'ebox/flex-basis (nth 2 value)))
    (_ (error "Ebox flex requires none, auto, initial, a factor, or (grow shrink basis): %S"
              value))))

(defun ebox-style--normalizer (name)
  "Return schema normalizer named NAME."
  (pcase name
    ('color #'ebox-style--parse-color)
    (_ #'identity)))

(defun ebox-style--shorthand (name)
  "Return shorthand expander named NAME."
  (alist-get
   name
   '((padding . ebox-style--padding-shorthand)
     (padding-inline . ebox-style--padding-inline-shorthand)
     (padding-block . ebox-style--padding-block-shorthand)
     (margin . ebox-style--margin-shorthand)
     (margin-inline . ebox-style--margin-inline-shorthand)
     (margin-block . ebox-style--margin-block-shorthand)
     (border . ebox-style--border-shorthand)
     (border-top . ebox-style--border-top-shorthand)
     (border-right . ebox-style--border-right-shorthand)
     (border-bottom . ebox-style--border-bottom-shorthand)
     (border-left . ebox-style--border-left-shorthand)
     (border-top-present . ebox-style--border-top-present-shorthand)
     (border-width . ebox-style--border-width-shorthand)
     (border-style . ebox-style--border-style-shorthand)
     (border-color . ebox-style--border-color-shorthand)
     (gap . ebox-style--gap-shorthand)
     (grid-column-span . ebox-style--grid-column-span-shorthand)
     (grid-row-span . ebox-style--grid-row-span-shorthand)
     (flex-flow . ebox-style--flex-flow-shorthand)
     (flex . ebox-style--flex-shorthand))))

(provide 'ebox-style-schema)

;;; ebox-style-schema.el ends here
