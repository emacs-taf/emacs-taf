;;; etaf-hints.el --- Vimium-style quick jump hints extension for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.1.5
;; Package-Requires: ((emacs "29.1") (etaf "0.3.24") (etaf-ui "0.3.20") (etaf-ext "0.1.5"))
;; Keywords: convenience, extensions, ui
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Standalone Vimium-style quick-jump extension built strictly on `etaf' and
;; `etaf-ext' public APIs.  Delegates target collection, prefix-free code
;; generation, floating hint badges, and transient input handling to core
;; `etaf-quick-jump', adding `etaf-ext' command registration, custom alphabet
;; binding, and a live mode-line badge.
;;
;; Public API
;;
;; Load this package with (require 'etaf-hints) after adding this repository,
;; ETAF, ETAF UI, ETAF Ext, Ebox and ECSS roots to `load-path'.  Only the
;; interfaces listed below are supported for use by other packages; unlisted
;; symbols are internal even without a double hyphen.  docs/manual.md contains
;; workflows.
;;
;; Variable: etaf-hints-alphabet
;; String of characters used to generate prefix-free quick-jump hint codes.
;;
;; Function: etaf-hints-register ()
;;;###autoload (autoload 'etaf-hints-register "etaf-hints" nil nil)
;; Register or re-register the `etaf-hints' extension inside `etaf-ext'.
;;
;; Function: etaf-hints-start (&optional runtime)
;;;###autoload (autoload 'etaf-hints-start "etaf-hints" nil t)
;; Interactive command activating quick-jump hint badges on mounted RUNTIME.
;;
;; Function: etaf-hints-input (keys &optional runtime)
;;;###autoload (autoload 'etaf-hints-input "etaf-hints" nil nil)
;; Feed hint character string KEYS into the active hint session on RUNTIME.
;; Return `:activated', `:prefix' or `:cancelled'.
;;
;; Function: etaf-hints-cancel (&optional runtime)
;;;###autoload (autoload 'etaf-hints-cancel "etaf-hints" nil t)
;; Interactive command cancelling any active hint overlay on RUNTIME.
;;
;; Function: etaf-hints-active-codes (&optional runtime)
;;;###autoload (autoload 'etaf-hints-active-codes "etaf-hints" nil nil)
;; Return alist of `(CODE . HOST-REF)' currently displayed on RUNTIME, or nil.

;;; Code:

(require 'cl-lib)
(require 'etaf)
(require 'etaf-ext)

(defgroup etaf-hints nil
  "Vimium-style quick-jump hints extension for ETAF."
  :group 'etaf-ext
  :prefix "etaf-hints-")

(defcustom etaf-hints-alphabet "asdfghjklqwertyuiop"
  "Characters used to generate prefix-free quick-jump hint labels."
  :type 'string
  :group 'etaf-hints)

(defun etaf-hints--runtime (&optional runtime)
  "Resolve mounted RUNTIME, defaulting to current ETAF Runtime."
  (or runtime (etaf-current-runtime)
      (etaf-runtime-for-buffer (current-buffer))))

(defun etaf-hints--cmd-jump (ctx)
  "Activate quick-jump hints on CTX via core `etaf-quick-jump'."
  (let ((rt (etaf-ext-ctx-runtime ctx)))
    (if (etaf-ext-ctx-state ctx)
        (progn
          (etaf-quick-jump-cancel rt)
          (etaf-ext-ctx-set-state ctx nil)
          nil)
      (let* ((etaf-key-quick-jump-alphabet etaf-hints-alphabet)
             (codes (etaf-quick-jump nil rt)))
        (if (null codes)
            (progn
              (etaf-ext-notify ctx "快捷跳转"
                               :detail "当前视口内没有可点击或可聚焦元素")
              nil)
          (etaf-ext-ctx-set-state ctx (list :codes codes :prefix ""))
          codes)))))

(defun etaf-hints--badge (ctx)
  "Return compact mode-line badge text while hints are active on CTX."
  (when-let* ((st (etaf-ext-ctx-state ctx))
              (codes (plist-get st :codes)))
    (list :text (format "跳%d" (length codes)) :variant 'warning)))

(defun etaf-hints--on-detach (ctx)
  "Cleanly exit any active hint session on detach."
  (when (etaf-ext-ctx-state ctx)
    (etaf-ext-ctx-set-state ctx nil)
    (let ((rt (etaf-ext-ctx-runtime ctx)))
      (when (and rt (etaf-runtime-mounted-p rt))
        (etaf-quick-jump-cancel rt)))))

;;;; Public API

;;;###autoload
(defun etaf-hints-start (&optional runtime)
  "Activate Vimium-style quick-jump hints on mounted RUNTIME."
  (interactive)
  (etaf-ext-run-command 'etaf-hints 'jump runtime))

(defun etaf-hints-input (keys &optional runtime)
  "Feed hint letter string KEYS into the active hint session on RUNTIME.
Return `:activated', `:prefix', or `:cancelled'."
  (let* ((rt (etaf-hints--runtime runtime))
         (ctx (and rt (etaf-ext-context 'etaf-hints rt)))
         (result (if (and rt (stringp keys))
                     (etaf-quick-jump-input keys rt)
                   :cancelled)))
    (when ctx
      (if (eq result :prefix)
          (when-let* ((st (etaf-ext-ctx-state ctx)))
            (let* ((next-prefix (concat (or (plist-get st :prefix) "")
                                        (downcase keys)))
                   (filtered (cl-remove-if-not
                              (lambda (pair)
                                (string-prefix-p next-prefix (car pair)))
                              (plist-get st :codes))))
              (etaf-ext-ctx-set-state ctx (list :codes filtered
                                                :prefix next-prefix))))
        (etaf-ext-ctx-set-state ctx nil)))
    result))

;;;###autoload
(defun etaf-hints-cancel (&optional runtime)
  "Cancel active quick-jump hints on RUNTIME."
  (interactive)
  (let ((rt (etaf-hints--runtime runtime)))
    (when (and rt (etaf-runtime-mounted-p rt))
      (etaf-quick-jump-cancel rt))
    (when-let* ((ctx (and rt (etaf-ext-context 'etaf-hints rt))))
      (etaf-ext-ctx-set-state ctx nil)))
  t)

(defun etaf-hints-active-codes (&optional runtime)
  "Return alist of `(CODE . HOST-REF)' currently displayed by `etaf-hints'."
  (when-let* ((rt (etaf-hints--runtime runtime))
              (ctx (etaf-ext-context 'etaf-hints rt))
              (st (etaf-ext-ctx-state ctx)))
    (plist-get st :codes)))

(defun etaf-hints-register ()
  "Register the standalone `etaf-hints' extension inside `etaf-ext'."
  (etaf-ext-define etaf-hints
    :name "快捷跳转 (Hints)"
    :version "0.1.4"
    :icon "跳"
    :tone 'warning
    :prefix-hint "f"
    :description "在当前 ETAF 页面所有可见可交互元素旁浮现无前缀冲突的字母标签，键入字母直达点击或聚焦。"
    :activation 'on-command
    :matches '(:apps t)
    :priority 20
    :debounce 0.05
    :permissions '(keys notify)
    :commands '((jump :subkey "f" :suggested-key "M-f" :label "显示快捷跳转标签" :fn etaf-hints--cmd-jump))
    :badge #'etaf-hints--badge
    :on-detach #'etaf-hints--on-detach))

(etaf-hints-register)

(provide 'etaf-hints)
;;; etaf-hints.el ends here
