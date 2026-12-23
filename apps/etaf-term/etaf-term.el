;;; etaf-term.el --- Native-feel terminal emulator for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later
;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27") (etaf-data "0.1.0") (etaf-shell "0.1.0") (etaf-ui "0.3.22") (etaf-db "0.1.6"))
;; Keywords: terminals, processes, tools, ui
;; URL: https://github.com/emacs-taf/etaf-term

;;; Commentary:

;; Public API
;;
;; Load this package with (require 'etaf-term) after adding this repository
;; and the ETAF core packages to `load-path'.  `etaf-term' pairs a native
;; `libghostty-vt' dynamic module (`etaf-term-vt', background PTY thread +
;; O(dirty) row polling) with ETAF's retained view layer so the terminal stays
;; clean, fast and indistinguishable from an external terminal while seamlessly
;; integrating with `etaf-ext', `etaf-island', `etaf-db', `etaf-desktop' and
;; `etaf-posframe'.
;;
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from
;; consumers.  This Commentary is the authoritative export list;
;; implementations and precise docstrings remain beside their definitions, and
;; `docs/manual.md' contains workflows.
;;
;; Variable: etaf-term-shell
;; Default shell program spawned for new terminal sessions.
;; Defaults to `$SHELL' or `/bin/zsh'.
;;
;; Variable: etaf-term-scrollback-limit
;; Maximum scrollback lines retained per terminal session in libghostty-vt.
;; Defaults to 20000.
;;
;; Variable: etaf-term-shell-integration
;; When non-nil, inject bundled shell integration scripts (zsh/bash/fish) for
;; OSC 7 working directory tracking and OSC 133 prompt/command boundaries.
;;
;; Variable: etaf-term-frame-interval
;; Coalescing interval in seconds between native wakeup notifications and
;; dirty-row polling (default 0.016, ~60 Hz).
;;
;; Variable: etaf-term-kill-buffer-on-exit
;; Controls closing the terminal when its shell exits (`t' always close,
;; `zero-only' close on exit status 0, or `nil' keep open with restart banner).
;;
;; Variable: etaf-term-semi-char-exceptions
;; Key prefixes kept by Emacs while the terminal is in `semi-char' input mode
;; (default C-x, M-x, C-h, C-g, M-:, M-o).
;;
;; Variable: etaf-term-char-escape-key
;; Escape chord that leaves `char' full-passthrough mode back to `semi-char'
;; (default "C-q"; pressing twice sends the literal control key).
;;
;; Variable: etaf-term-ansi-palette-dark
;; 16-color ANSI palette vector used in dark appearance.
;;
;; Variable: etaf-term-ansi-palette-light
;; 16-color ANSI palette vector used in light appearance.
;;
;; Variable: etaf-term-db-file
;; SQLite database file storing command history (metadata + split output table)
;; via `etaf-db'.  Set to nil for in-memory only.
;;
;; Variable: etaf-term-history-ignore-patterns
;; List of regexps matching commands excluded from persistent history (defaults
;; skip leading-space commands and secret/token assignments).
;;
;; Variable: etaf-term-history-max-output-chars
;; Maximum output characters persisted per command in the split output table.
;;
;; Variable: etaf-term-eval-cmds
;; Whitelist alist of (NAME . FUNCTION) commands allowed from OSC 51;E
;; terminal-to-Emacs bridge sequences.
;;
;; Variable: etaf-term-activity-min-duration-ms
;; Minimum command duration in milliseconds before command completion publishes
;; a notification via `etaf-notify'.
;;
;; Variable: etaf-term-keys
;; Customizable alist mapping `etaf-term' copy/navigation actions to key strings.
;;
;; Component: etaf-term-surface (&key pane palette (focused t) (ref 'term-surface) on-activate on-scroll)
;; Parameters:
;; :pane — Required live terminal pane object owned by an `etaf-term' session.
;; :palette — Optional semantic palette plist or reactive source.
;; :focused — Boolean indicating active cursor focus styling; default t.
;; :ref — Host reference symbol used for `etaf-passthrough-begin'; default `term-surface'.
;; :on-activate — Optional function (pane) called on pointer press.
;; :on-scroll — Optional function (pane offset) called on wheel scroll.
;;
;; Embeddable fixed-grid terminal surface backed by `libghostty-vt'.  Binds
;; each visible terminal row to an independent retained `etaf-ref' so dirty
;; terminal rows patch in O(dirty).
;;
;; Function: etaf-term-open (&optional dir name)
;;;###autoload (autoload 'etaf-term-open "etaf-term" nil t)
;; Open the `etaf-term' buffer rooted at DIR (default `default-directory'),
;; reusing an existing buffer of NAME if already live.  Preserves the user's
;; mode-line and publishes `:meta' for `etaf-ext'.
;;
;; Function: etaf-term-project ()
;;;###autoload (autoload 'etaf-term-project "etaf-term" nil t)
;; Open or focus an `etaf-term' buffer rooted at the current project's root.
;;
;; Function: etaf-term-popup (&optional dir)
;;;###autoload (autoload 'etaf-term-popup "etaf-term" nil t)
;; Toggle a compact drop-down terminal in a bottom side window rooted at DIR.
;;
;; Function: etaf-term-close (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-term-close "etaf-term" nil t)
;; Close the standalone `etaf-term' application buffer and release all PTYs.
;;
;; Function: etaf-term-doctor ()
;;;###autoload (autoload 'etaf-term-doctor "etaf-term" nil t)
;; Diagnose `libghostty-vt' native module loading, shell integration scripts
;; and SQLite storage; return a diagnostic plist.
;;
;; Function: etaf-term-create (&key cwd program args name (cols 100) (rows 30) headless embedded)
;;;###autoload (autoload 'etaf-term-create "etaf-term" nil nil)
;; Create a new `etaf-term' session.  Callable with zero arguments by host
;; registries (`etaf-desktop', `etaf-posframe'); set HEADLESS non-nil to drive
;; the VT emulator without spawning a PTY.
;;
;; Function: etaf-term-view (&optional session quit)
;;;###autoload (autoload 'etaf-term-view "etaf-term" nil nil)
;; Return a mountable ETAF View for terminal SESSION.  Leave QUIT nil when
;; embedding in another host so the host owns closing keys.
;;
;; Function: etaf-term-close-session (session)
;;;###autoload (autoload 'etaf-term-close-session "etaf-term" nil nil)
;; Close terminal SESSION and release its PTYs, worker threads, wakeup sockets,
;; timers, temporary shell integration files and live activities.
;;
;; Function: etaf-term-state (session)
;;;###autoload (autoload 'etaf-term-state "etaf-term" nil nil)
;; Return a public read-only state snapshot plist describing SESSION.
;;
;; Function: etaf-term-send-text (session text)
;;;###autoload (autoload 'etaf-term-send-text "etaf-term" nil nil)
;; Send UTF-8 TEXT to SESSION's active pane PTY (or feed directly if headless).
;;
;; Function: etaf-term-feed (session bytes)
;;;###autoload (autoload 'etaf-term-feed "etaf-term" nil nil)
;; Feed raw VT output BYTES directly into SESSION's active pane and flush rows.
;;
;; Function: etaf-term-set-mode (session mode)
;;;###autoload (autoload 'etaf-term-set-mode "etaf-term" nil nil)
;; Switch SESSION's active pane input mode to `semi-char', `char', `nav' or
;; `composer', updating raw key passthrough and Composer visibility.
;;
;; Function: etaf-term-screen-text (session)
;;;###autoload (autoload 'etaf-term-screen-text "etaf-term" nil nil)
;; Return plain UTF-8 text of SESSION's active terminal screen and scrollback.
;;
;; Function: etaf-term-visible-lines (session)
;;;###autoload (autoload 'etaf-term-visible-lines "etaf-term" nil nil)
;; Return a list of plain visible row strings for SESSION's active pane.
;;
;; Function: etaf-term-new-tab (session &key cwd name)
;;;###autoload (autoload 'etaf-term-new-tab "etaf-term" nil nil)
;; Create and select a new terminal tab inside SESSION, returning its pane ID.
;;
;; Function: etaf-term-split (session &optional direction)
;;;###autoload (autoload 'etaf-term-split "etaf-term" nil nil)
;; Split SESSION's active tab along DIRECTION (`horizontal' or `vertical').
;;
;; Function: etaf-term-toggle-zoom (session)
;;;###autoload (autoload 'etaf-term-toggle-zoom "etaf-term" nil nil)
;; Toggle zoom state for SESSION's active split pane.
;;
;; Function: etaf-term-open-dialog (session kind)
;;;###autoload (autoload 'etaf-term-open-dialog "etaf-term" nil nil)
;; Open modal dialog KIND (`search', `history', or nil to close) on SESSION.
;;
;; Function: etaf-term-search-history (&optional query limit)
;;;###autoload (autoload 'etaf-term-search-history "etaf-term" nil nil)
;; Search persisted `etaf-db' command history by substring QUERY up to LIMIT.
;;
;; Variable: etaf-term-theme
;; Unified per-application theme configuration (`tokyo-night' Day / Storm by
;; default; accepts `inherit', any `etaf-ui' family, `light'/`dark'/`auto',
;; or `(:family ... :appearance ...)').

;;; Code:

(require 'etaf)
(require 'etaf-ui)
(require 'etaf-db)

;;;###autoload
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-term")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-term.el" dir))
                                (file-exists-p (expand-file-name "etaf-term.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf-term-theme)
(require 'etaf-term-backend)
(require 'etaf-term-keys)
(require 'etaf-term-store)
(require 'etaf-term-bridge)
(require 'etaf-term-surface)
(require 'etaf-term-views)
(require 'etaf-term-app)
(require 'etaf-term-translate)

;;;###autoload
(with-eval-after-load 'etaf-shell
  (etaf-app-register 'etaf-term
    :title "终端"
    :icon ">_"
    :category 'system
    :theme 'tokyo-night
    :feature 'etaf-term
    :open 'etaf-term-open
    :hosts '(buffer desktop panel)
    :session '(:create etaf-term-create
               :view etaf-term-view
               :close etaf-term-close-session
               :keep-alive t
               :multiple-instances t)
    :window '(:width 860 :height 28 :min-width 480 :min-height 12)
    :panel '(:width 96 :height 26 :at frame-bottom-center :focusable t :draggable t)))

(provide 'etaf-term)
;;; etaf-term.el ends here
