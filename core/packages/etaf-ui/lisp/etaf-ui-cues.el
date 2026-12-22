;;; etaf-ui-cues.el --- Quiet compatibility stubs for legacy cue components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;;
;; Zero-noise compatibility stubs preserving `etaf-ui' public symbols while
;; applications migrate away from legacy region badges and `1..9' gutters.
;; Region headers render plain titles without `[w]/[t]/[r]' badges, and number
;; gutters collapse cleanly without wasting 2ch horizontal margins.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'etaf)
(require 'etaf-ui-style)

(defun etaf-ui--cue-string (value)
  "Resolve reactive VALUE to a display string."
  (let ((v (if (or (etaf-ref-p value) (etaf-computed-p value))
               (etaf-value value)
             value)))
    (cond ((null v) "")
          ((stringp v) v)
          (t (format "%s" v)))))

;;;###autoload
(defun etaf-ui-cue-state (&optional runtime)
  "Return nil; legacy dynamic key-cue snapshots are retired.
Optional RUNTIME is accepted for caller compatibility."
  (ignore runtime)
  nil)

;;;###autoload
(defun etaf-ui-region-border-color (region-id &optional default-border)
  "Return DEFAULT-BORDER or Theme `:ui-panel-border'.
REGION-ID is accepted for caller compatibility."
  (ignore region-id)
  (or default-border
      (plist-get (etaf-ui--style-tokens :ui-panel-border) :ui-panel-border)))

(etaf-define-component etaf-key-cue
    (&key shortcut tone width fallback visible-p)
  "Quiet compatibility stub rendering only FALLBACK when supplied."
  :render
  (progn
    (ignore shortcut tone width visible-p)
    (let ((fstr (and fallback (etaf-ui--cue-string fallback))))
      (if (and fstr (not (string-empty-p fstr)))
          (etaf-node 'text nil (list fstr))
        (etaf-node 'fragment nil nil)))))

(etaf-define-component etaf-region-badge (&key region-id shortcut label)
  "Render plain section LABEL without legacy single-letter corner badges."
  :render
  (progn
    (ignore region-id shortcut)
    (let ((lstr (and label (etaf-ui--cue-string label))))
      (if (and lstr (not (string-empty-p lstr)))
          (let ((tokens (etaf-ui--style-tokens :ui-fg)))
            (etaf-node 'text
                       (list :color (plist-get tokens :ui-fg)
                             :font-weight 'bold)
                       (list lstr)))
        (etaf-node 'fragment nil nil)))))

(etaf-define-component etaf-number-gutter (&key ref fallback width)
  "Quiet compatibility stub omitting `1..9' row gutters unless FALLBACK is set."
  :render
  (progn
    (ignore ref width)
    (let ((fstr (and fallback (etaf-ui--cue-string fallback))))
      (if (and fstr (not (string-empty-p fstr)))
          (etaf-node 'text nil (list fstr))
        (etaf-node 'fragment nil nil)))))

(etaf-define-component etaf-action-strip (&key ref)
  "Quiet compatibility stub; item actions now use `etaf-action-menu'."
  :render
  (progn
    (ignore ref)
    (etaf-node 'fragment nil nil)))

(defun etaf-ui--hint-bar-item (key label muted)
  "Build one compact `[KEY] LABEL' pair for `etaf-key-hint-bar'."
  (let ((cap (if (and (> (length key) 1)
                      (string-prefix-p "[" key)
                      (string-suffix-p "]" key))
                 key
               (format "[%s]" key))))
    (etaf-node
     'flex (list :align-items 'center :flex-shrink 0 :gap '((lh 0) (ch 1)))
     (list (etaf-node 'text (list :color muted) (list cap))
           (etaf-node 'text (list :color muted) (list label))))))

(etaf-define-component etaf-key-hint-bar
    (&key items show-regions show-numbers (show-core t))
  "Render a compact single-line bottom keyboard hint bar."
  :render
  (progn
    (ignore show-regions show-numbers)
    (let* ((tokens (etaf-ui--style-tokens :ui-muted-fg))
           (muted (or (plist-get tokens :ui-muted-fg) "#687386"))
           (parts nil))
      (dolist (it items)
        (let ((k (and (consp it) (if (keywordp (car it)) (plist-get it :key) (car it))))
              (l (and (consp it) (if (keywordp (car it)) (plist-get it :label) (cdr it)))))
          (when (and (stringp k) (stringp l))
            (push (etaf-ui--hint-bar-item k l muted) parts))))
      (when show-core
        (when (and (boundp 'etaf-key-quick-jump) (stringp etaf-key-quick-jump))
          (push (etaf-ui--hint-bar-item etaf-key-quick-jump "Jump" muted) parts))
        (when (and (boundp 'etaf-key-palette-open) (stringp etaf-key-palette-open))
          (push (etaf-ui--hint-bar-item etaf-key-palette-open "Commands" muted) parts))
        (when (and (boundp 'etaf-key-help-open) (stringp etaf-key-help-open))
          (push (etaf-ui--hint-bar-item etaf-key-help-open "Help" muted) parts)))
      (etaf-node 'flex
                 (list :class "etaf-key-hint-bar"
                       :width 'stretch :align-items 'center
                       :flex-wrap 'nowrap :overflow 'hidden
                       :gap '((lh 0) (ch 2)) :color muted)
                 (nreverse parts)))))

(provide 'etaf-ui-cues)
;;; etaf-ui-cues.el ends here
