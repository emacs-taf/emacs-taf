;;; etaf-ui-style.el --- Internal styling for ETAF UI Components -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; Private catalog styling.  ETAF owns color math and Theme; this module only
;; supplies fallback values for the semantic tokens consumed by official
;; Components and thin helpers delegating to `etaf''s public color/style APIs.

;;; Code:

(require 'cl-lib)
(require 'etaf)

(defconst etaf-ui--style-palette
  '(:ui-fg "#252A2E"
    :ui-bg "#FFFDF8"
    :ui-border "#687386"
    :ui-muted-fg "#526174"
    :ui-danger-fg "#FF6B6B"
    :ui-success-fg "#2F6B43"
    :ui-success-bg "#DCEBDD"
    :ui-success-border "#6D8A73"
    :ui-danger-bg "#FFF0F0"
    :ui-danger-border "#CF6A6A"
    :ui-warning-fg "#8A4B08"
    :ui-warning-bg "#FFF3D6"
    :ui-warning-border "#D99A2B"
    :ui-info-fg "#155E75"
    :ui-info-bg "#E0F2FE"
    :ui-info-border "#38A3C7"
    :ui-disabled-fg "#687386"
    :ui-disabled-bg "#E5E7EB"
    :ui-disabled-border "#9CA3AF"
    ;; Buttons and selection controls are tonal pills: primary fills the
    ;; accent, secondary and selected states use its soft tint.
    :ui-button-primary-fg "#FFFFFF"
    :ui-button-primary-bg "#2F6FE4"
    :ui-button-primary-hover-bg (etaf-theme-token :ui-button-primary-bg "#2F6FE4"
                                                   etaf-state-hover-deepen)
    :ui-button-secondary-fg "#1F4FB0"
    :ui-button-secondary-bg "#DCE7FA"
    :ui-button-secondary-hover-bg (etaf-theme-token :ui-button-secondary-bg "#DCE7FA"
                                                     etaf-state-hover-shift)
    :ui-button-ghost-fg "#252A2E"
    :ui-button-ghost-hover-bg (etaf-theme-token :ui-bg "#FFFDF8"
                                                 etaf-state-hover-shift)
    :ui-checkbox-enabled-fg "#252A2E"
    :ui-checkbox-disabled-fg "#6B7280"
    :ui-table-border "#687386"
    :ui-table-selected-fg "#2F6B43"
    :ui-table-selected-bg "#DCEBDD"
    :ui-data-grid-error-fg "#FF6B6B"
    :ui-pagination-muted-fg "#526174"
    :ui-panel-fg "#252A2E"
    :ui-panel-bg "#FFFDF8"
    :ui-panel-hover-bg (etaf-theme-token :ui-panel-bg "#FFFDF8"
                                         etaf-state-hover-shift)
    :ui-panel-border "#687386"
    ;; Desktop surface tokens.  Bars, windows, dividers and pickers read
    ;; these so a Desktop Theme restyles the whole shell through paint slots.
    :ui-accent "#2F6FE4"
    :ui-accent-fg "#FFFFFF"
    :ui-accent-soft-bg "#DCE7FA"
    :ui-shell-bg "#E3E9F0"
    :ui-shell-fg "#16202C"
    :ui-shell-muted-fg "#66727F"
    :ui-shell-item-fg "#4A5664"
    :ui-shell-item-minimized-fg "#98A3AF"
    :ui-window-bg "#FFFFFF"
    :ui-window-fg "#16202C"
    :ui-window-border "#D6DEE7"
    :ui-window-title-bg "#F7F9FC"
    :ui-window-title-fg "#7B8794"
    :ui-window-title-active-fg "#16202C"
    :ui-divider-bg "#DCE3EB"
    :ui-search-bg "#EEF2F6"
    :ui-search-fg "#16202C"
    :ui-picker-item-bg "#F7F9FC"
    :ui-picker-item-fg "#16202C"
    :ui-picker-item-muted-fg "#66727F"
    :ui-cue-inactive-bg "#EFF1F4"
    :ui-cue-inactive-fg "#656D76"
    :ui-cue-inactive-border "#D0D7DE"
    :ui-cue-calm-bg "#F3F4F6"
    :ui-cue-calm-fg "#4B5563"
    :ui-cue-calm-border "#D0D7DE"
    :ui-cue-active-bg "#DCE7FA"
    :ui-cue-active-fg "#2F6FE4"
    :ui-cue-active-border "#7BA3EC"
    :ui-cue-flash-bg "#2F6FE4"
    :ui-cue-flash-fg "#FFFFFF"
    :ui-cue-flash-border "#2F6FE4"
    :ui-region-active-border "#7BA3EC"
    :ui-region-flash-border "#2F6FE4")
  "Fallback values for semantic tokens used by ETAF UI Components.")

(defun etaf-ui--style-tokens (&rest keys)
  "Return deferred ETAF Theme values for private catalog token KEYS."
  (let (result)
    (dolist (key keys result)
      (setq result
            (plist-put
             result key
             (etaf-theme-token key (plist-get etaf-ui--style-palette key)))))))

(defun etaf-ui--style-token (key)
  "Return the deferred ETAF Theme value for private catalog token KEY."
  (etaf-theme-token key (plist-get etaf-ui--style-palette key)))

(defun etaf-ui--current-theme ()
  "Return the currently injected Theme plist, or nil when absent."
  (let* ((raw (etaf-inject 'theme))
         (val (if (or (etaf-ref-p raw) (etaf-computed-p raw))
                  (etaf-value raw)
                raw)))
    (when (and (proper-list-p val) (zerop (% (length val) 2)))
      val)))

(defun etaf-ui--resolve-color (value &optional theme)
  "Resolve deferred Theme token or token keyword VALUE to `#RRGGBB'.
THEME defaults to the injected Theme plist, falling back to
`etaf-ui--style-palette'."
  (let* ((palette (or theme (etaf-ui--current-theme)))
         (resolved
          (cond
           ((keywordp value)
            (let ((raw (or (and palette (plist-get palette value))
                           (plist-get etaf-ui--style-palette value))))
              (if (etaf-theme-token-p raw)
                  (etaf-ui--resolve-color raw palette)
                raw)))
           ((etaf-theme-token-p value)
            (let* ((key (nth 1 value))
                   (default (nth 2 value))
                   (transform (nth 3 value))
                   (raw (or (and palette (plist-get palette key))
                            default
                            (plist-get etaf-ui--style-palette key)))
                   (val (etaf-ui--resolve-color raw palette)))
              (if transform (funcall transform val) val)))
           (t value))))
    (or (and (stringp resolved) (etaf-color-hex resolved))
        resolved)))

(defun etaf-ui--color-hex (color)
  "Return COLOR as `#RRGGBB' via `etaf-color-hex'."
  (etaf-color-hex color))

(defun etaf-ui--color-luminance (color)
  "Return WCAG relative luminance of COLOR via `etaf-color-luminance'."
  (etaf-color-luminance color))

(defun etaf-ui--state-hover-shift (color)
  "Return COLOR shifted for a tonal or ghost control's hover fill."
  (etaf-state-hover-shift color))

(defun etaf-ui--state-hover-deepen (color)
  "Return COLOR shifted for a filled control's hover fill."
  (etaf-state-hover-deepen color))

(defun etaf-ui--style-border (value &optional width)
  "Return canonical border VALUE via `etaf-style-border'."
  (etaf-style-border value width))

(provide 'etaf-ui-style)
;;; etaf-ui-style.el ends here
