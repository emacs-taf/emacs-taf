;;; etaf-shell.el --- Application lifecycle, panes, activities, quick-jump, palette and help for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (ebox "3.1.20") (etaf "0.3.27") (etaf-ui "0.3.22"))
;; Keywords: ui, tools, convenience
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Workspace shell primitives layered above ETAF and ETAF UI: application
;; lifecycle and registry, workspace panes, cross-app live activities and
;; notifications, command palette, mnemonic action menu, quick-jump hints,
;; caret selection mode and searchable keyboard help.
;;
;; Public API
;;
;; Load this package with (require 'etaf-shell) after adding the repository
;; root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.
;;
;; Function: etaf-app-open (name view &key app state on-fit on-close background foreground (cursor 'inherit) mode-line (display t) mount-options meta renderer)
;;;###autoload (autoload 'etaf-app-open "etaf-shell" nil nil)
;; Open VIEW as the application buffer NAME and return the buffer.
;; Optional APP names the registered application symbol (stored for
;; `etaf-app-id' and merged into `:meta' as `:app' when omitted there).
;; An application is one named buffer showing one mounted View; this is its
;; lifecycle entry, replacing per-application buffer setup, resize hooks and
;; face remapping.  An open application of the same NAME closes first.  The
;; buffer gets canvas settings (truncated lines without hscroll or a
;; truncation glyph, zero scroll margins, no line numbers) and shows through
;; DISPLAY: t selects it in the selected window regardless of the user's
;; `display-buffer' rules, a function receives the buffer, nil leaves it
;; undisplayed (useful in tests).
;; ON-FIT, a function of the display window, runs in the buffer before VIEW
;; mounts and again, in one reactive batch, after each settled change of
;; that window's size or identity and after text scaling, including under a
;; fixed viewport; transient UI borrowing lines does not run it.  Fit page
;; sizes, row budgets or a fixed canvas there instead of in a resize hook.
;; ON-CLOSE, a function of no arguments, runs once in the buffer when the
;; buffer is killed, `etaf-app-close' closes it or a reopen replaces it,
;; while VIEW is still mounted; Emacs exit is not covered, so persist state
;; that must survive it from `kill-emacs-hook'.  BACKGROUND and FOREGROUND,
;; each a colour string, ref, computed or zero-argument function, remap the
;; default face so cells the View does not paint match it; reactive sources
;; repaint when they change.  CURSOR, unless `inherit' (the default), sets
;; `cursor-type' before mounting, which is the cursor the Runtime restores.
;; MODE-LINE nil (the default) hides the mode line, t keeps it and another
;; value becomes `mode-line-format'.  STATE is what `etaf-app-state' returns.
;; MOUNT-OPTIONS, a plist or a function of the display window (nil when
;; undisplayed) returning one, go to `etaf-mount'; a function runs in the
;; buffer after ON-FIT, so a fixed viewport height can come from the fitted
;; state.  META, when non-nil, supplies a Runtime metadata plist (identifying
;; `:app', `:kind', `:uri', `:title' or reactive sources) merged into `:meta'
;; mount options.  RENDERER, when non-nil, selects the rendering backend
;; (`text', `auto', `gpu', or `gpu-mock') and is merged into `:renderer' mount
;; options unless MOUNT-OPTIONS already specifies one.  When mounting fails
;; the application closes, the buffer is killed and the error propagates.
;; Declare keys with the root Host's `:keys'.
;;
;; Function: etaf-app-close (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-app-close "etaf-shell" nil t)
;; Close the application in BUFFER-OR-NAME, by default the current buffer.
;; Run its close function, unmount its View and kill the buffer; return t.
;; A buffer without an open application signals `user-error'.  A close
;; function error propagates after the buffer is gone; killing the buffer
;; directly reports that error as a message instead.
;;
;; Function: etaf-app-state (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-app-state "etaf-shell" nil nil)
;; Return the STATE given to `etaf-app-open' for the open application in
;; BUFFER-OR-NAME (default the current buffer), or nil.  Commands use it to
;; find their application from the buffer they run in; the close function
;; still sees it.
;;
;; Function: etaf-app-buffer (name)
;;;###autoload (autoload 'etaf-app-buffer "etaf-shell" nil nil)
;; Return the buffer of the open application NAME, or nil.  An entry command
;; that should reselect an open application instead of reopening it checks
;; this first.
;;
;; Function: etaf-app-id (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-app-id "etaf-shell" nil nil)
;; Return the application ID symbol of the open application in BUFFER-OR-NAME
;; (default the current buffer), or nil when unbound.
;;
;; Hook: etaf-app-register-functions
;; Abnormal hook run as `(FN ID MANIFEST)' whenever `etaf-app-register'
;; registers or updates an application manifest, enabling layers such as
;; `etaf-ui' to provision per-application theme options automatically.
;;
;; Function: etaf-app-register (id &rest spec)
;;;###autoload (autoload 'etaf-app-register "etaf-shell" nil nil)
;; Register or update ETAF application manifest ID from keyword plist SPEC.
;; Validates `:title' (required), optional `:feature', `:icon', `:category',
;; `:description', `:hosts' (subset of `buffer', `desktop', `panel', `pip'),
;; `:open', `:session' (`:create', `:view', optional `:close', `:keep-alive',
;; `:multiple-instances'), `:window', `:panel', `:file-extensions',
;; `:capabilities', `:doctor' and `:theme' (default theme symbol or keyword
;; plist).  Function entries accept unloaded symbols so autoloaded manifests
;; register with zero startup cost.  Signals `etaf-runtime-error' on invalid
;; specs; runs `etaf-app-register-functions' and returns a detached copy.
;;
;; Function: etaf-app-unregister (id)
;;;###autoload (autoload 'etaf-app-unregister "etaf-shell" nil nil)
;; Remove registered ETAF application ID from the registry and return t if it
;; existed, or nil otherwise.
;;
;; Function: etaf-app-get (id)
;;;###autoload (autoload 'etaf-app-get "etaf-shell" nil nil)
;; Return a detached manifest plist for registered application ID, or nil.
;;
;; Function: etaf-app-list (&optional host category)
;;;###autoload (autoload 'etaf-app-list "etaf-shell" nil nil)
;; Return detached manifests of registered ETAF applications sorted by ID,
;; optionally filtered by HOST (`buffer', `desktop', `panel' or `pip') and/or
;; CATEGORY (`media', `reading', `productivity', `communication', `game',
;; `system', `utility' or `other').
;;
;; Function: etaf-help (&optional runtime)
;;;###autoload (autoload 'etaf-help "etaf-shell" nil t)
;; Open read-only keyboard help as a modal inside RUNTIME's existing buffer.
;; Reflects the active composed keymap stack and restores focus and scroll
;; position on `Escape' or `C-g'.
;;
;; Function: etaf-help-close (&optional runtime)
;;;###autoload (autoload 'etaf-help-close "etaf-shell" nil t)
;; Close RUNTIME's help and restore its surviving focus and window start.
;;
;; Function: etaf-help-data (&optional runtime)
;;;###autoload (autoload 'etaf-help-data "etaf-shell" nil nil)
;; Return a defensive read-only snapshot reflected from RUNTIME's keymap stack.
;;
;; Variable: etaf-help-view-function
;; Nil (default), or a function of DATA and CLOSE returning a root-layer
;; modal help View.
;;
;; Function: etaf-palette (&optional runtime)
;;;###autoload (autoload 'etaf-palette "etaf-shell" nil t)
;; Choose and run an active keymap command, pane jump, extension action or
;; control of mounted RUNTIME by name.
;;
;; Function: etaf-action-menu (title actions &optional runtime target-ref)
;;;###autoload (autoload 'etaf-action-menu "etaf-shell" nil nil)
;; Open a compact single-key mnemonic action menu with TITLE and ACTIONS
;; (`(KEY LABEL COMMAND [:danger BOOL])' entries).
;;
;; Function: etaf-action-menu-close (&optional runtime)
;;;###autoload (autoload 'etaf-action-menu-close "etaf-shell" nil t)
;; Close any active `etaf-action-menu' on RUNTIME.
;;
;; Function: etaf-active-pane (&optional runtime)
;;;###autoload (autoload 'etaf-active-pane "etaf-shell" nil nil)
;; Return the active `:pane' `:id' symbol in mounted RUNTIME, or nil.
;;
;; Function: etaf-pane-focus (pane-id &optional runtime)
;;;###autoload (autoload 'etaf-pane-focus "etaf-shell" nil t)
;; Focus PANE-ID's effective entry in mounted RUNTIME and return its Host ref.
;;
;; Function: etaf-pane-next (&optional runtime)
;;;###autoload (autoload 'etaf-pane-next "etaf-shell" nil t)
;; Cycle focus to the next visible workspace `:pane' in mounted RUNTIME.
;;
;; Function: etaf-pane-previous (&optional runtime)
;;;###autoload (autoload 'etaf-pane-previous "etaf-shell" nil t)
;; Cycle focus to the previous visible workspace `:pane' in mounted RUNTIME.
;;
;; Variable: etaf-key-help-open
;; Fallback key sequence opening `etaf-help' (`"?"' by default, or nil).
;;
;; Variable: etaf-key-quick-jump
;; Fallback key sequence activating `etaf-quick-jump' (`"M-f"'), or nil.
;;
;; Variable: etaf-key-quick-jump-alphabet
;; Home-row-first alphabet used for prefix-free `etaf-quick-jump' hint codes.
;;
;; Variable: etaf-key-caret-toggle
;; Fallback key sequence toggling `etaf-caret-toggle' (`"C-c v"'), or nil.
;;
;; Variable: etaf-key-palette-open
;; Fallback key sequence opening `etaf-palette' (`":"'), or nil.
;;
;; Variable: etaf-palette-providers
;; Functions `(RUNTIME -> ((LABEL ANNOTATION FN) ...))' extending `etaf-palette'.
;;
;; Function: etaf-item-actions-open (host-ref &optional runtime)
;;;###autoload (autoload 'etaf-item-actions-open "etaf-shell" nil nil)
;; Compatibility entry forwarding `:item-actions' on HOST-REF to `etaf-action-menu'.
;;
;; Function: etaf-item-actions-open-current (&optional runtime)
;;;###autoload (autoload 'etaf-item-actions-open-current "etaf-shell" nil t)
;; Compatibility entry opening `:item-actions' on the nearest focused Host.
;;
;; Function: etaf-item-actions-close (&optional runtime restore-focus)
;;;###autoload (autoload 'etaf-item-actions-close "etaf-shell" nil nil)
;; Compatibility entry closing any active item action menu on RUNTIME.
;;
;; Function: etaf-item-actions-active-target (&optional runtime)
;;;###autoload (autoload 'etaf-item-actions-active-target "etaf-shell" nil nil)
;; Compatibility entry returning the active action-menu target Host ref.
;;
;; Function: etaf-item-actions-trigger (key-or-digit &optional runtime)
;;;###autoload (autoload 'etaf-item-actions-trigger "etaf-shell" nil nil)
;; Compatibility entry triggering KEY-OR-DIGIT in RUNTIME's active action menu.
;;
;; Function: etaf-quick-jump (&optional pane-only runtime)
;;;###autoload (autoload 'etaf-quick-jump "etaf-shell" nil t)
;; Show prefix-free quick-jump hints on visible controls in mounted RUNTIME.
;;
;; Function: etaf-quick-jump-input (keys &optional runtime)
;;;###autoload (autoload 'etaf-quick-jump-input "etaf-shell" nil nil)
;; Feed hint letter string KEYS into RUNTIME's active quick-jump session.
;;
;; Function: etaf-quick-jump-cancel (&optional runtime)
;;;###autoload (autoload 'etaf-quick-jump-cancel "etaf-shell" nil t)
;; Cancel any active quick-jump hint overlay on mounted RUNTIME.
;;
;; Function: etaf-caret-toggle (&optional runtime)
;;;###autoload (autoload 'etaf-caret-toggle "etaf-shell" nil t)
;; Toggle pure-keyboard caret reading and text-selection mode on RUNTIME.
;;
;; Function: etaf-caret-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-caret-active-p "etaf-shell" nil nil)
;; Return non-nil while keyboard caret selection mode is active on RUNTIME.
;;
;; Function: etaf-keys-effective-bindings (&optional runtime)
;;;###autoload (autoload 'etaf-keys-effective-bindings "etaf-shell" nil nil)
;; Return the reflected effective binding table for mounted RUNTIME.
;;
;; Function: etaf-keys-check-conflict (key &optional runtime)
;;;###autoload (autoload 'etaf-keys-check-conflict "etaf-shell" nil nil)
;; Check whether KEY conflicts with reserved interrupts or RUNTIME's active maps.
;;
;; Function: etaf-activity-publish (id plist)
;;;###autoload (autoload 'etaf-activity-publish "etaf-shell" nil nil)
;; Publish or update live cross-application activity ID from PLIST.
;; ID is a non-nil symbol, nonempty string or cons cell compared with `equal'.
;; PLIST carries `:title' (required nonempty string) and optional `:app',
;; `:kind' (`media', `timer', `task', `inbox', `schedule' or `status'),
;; `:state' (`active', `paused' or `idle'), `:priority' (number, default 50),
;; `:subtitle', `:compact', `:icon', `:tone', `:progress', `:meter',
;; `:actions', `:open' and `:owner-runtime' (auto-removes on unmount).
;; Returns a detached copy of the stored activity plist.  Signals
;; `etaf-runtime-error' on invalid arguments.
;;
;; Function: etaf-activity-remove (id)
;;;###autoload (autoload 'etaf-activity-remove "etaf-shell" nil nil)
;; Remove live cross-application activity ID and return non-nil if it existed.
;;
;; Function: etaf-activity-get (id)
;;;###autoload (autoload 'etaf-activity-get "etaf-shell" nil nil)
;; Return a detached copy of live cross-application activity ID, or nil.
;;
;; Function: etaf-activity-list (&optional kind)
;;;###autoload (autoload 'etaf-activity-list "etaf-shell" nil nil)
;; Return ordered detached snapshots of live activities, optionally for KIND.
;; Active activities precede paused and idle ones; ties break by descending
;; `:priority' and newest `:updated-at'.  Signals `etaf-runtime-error' on an
;; unknown KIND.
;;
;; Function: etaf-activity-ref ()
;;;###autoload (autoload 'etaf-activity-ref "etaf-shell" nil nil)
;; Return the shared reactive ref holding ordered live activity snapshots.
;; Shells subscribe to this ref instead of polling applications.
;;
;; Function: etaf-activity-invoke (id action-id)
;;;###autoload (autoload 'etaf-activity-invoke "etaf-shell" nil nil)
;; Invoke ACTION-ID (or `open') declared on live activity ID.
;; Signals `etaf-runtime-error' when ID or ACTION-ID is not registered.
;;
;; Hook: etaf-activity-change-functions
;; Hook run with `(EVENT ID ENTRY)' when live activities change.
;; EVENT is `publish' or `remove'; ENTRY is a detached plist or nil.
;; Individual observer errors are isolated.
;;
;; Function: etaf-notify (title &key id app detail (variant 'info) (ttl 5.0) group actions)
;;;###autoload (autoload 'etaf-notify "etaf-shell" nil nil)
;; Publish notification TITLE to ETAF shell consumers and return a detached entry.
;; VARIANT is `info', `success', `warning' or `danger'; TTL is nonnegative
;; seconds (0 disables auto-collapse).  When GROUP matches an existing entry,
;; replaces it in place with an incremented `:count'.  Falls back to `message'
;; when `etaf-notify-functions' has no observers.
;;
;; Function: etaf-notify-dismiss (&optional id)
;;;###autoload (autoload 'etaf-notify-dismiss "etaf-shell" nil nil)
;; Dismiss notification ID (or the newest entry when nil) and return remaining list.
;;
;; Function: etaf-notify-clear ()
;;;###autoload (autoload 'etaf-notify-clear "etaf-shell" nil nil)
;; Clear all stored ETAF notifications and return nil.
;;
;; Function: etaf-notify-list ()
;;;###autoload (autoload 'etaf-notify-list "etaf-shell" nil nil)
;; Return detached list of stored ETAF notifications, newest first.
;;
;; Function: etaf-notify-ref ()
;;;###autoload (autoload 'etaf-notify-ref "etaf-shell" nil nil)
;; Return the shared reactive ref holding stored ETAF notifications.
;;
;; Hook: etaf-notify-functions
;; Hook run with `(ENTRY)' when `etaf-notify' records a notification.
;; Individual observer errors are isolated.  Presence of an observer suppresses
;; the fallback echo-area message.
;;
;; Component: etaf-key-help (&key data on-close)
;; Parameters:
;; :data — Required snapshot plist returned by etaf-help-data, including string :title and scope/groups. Read-only descriptions, not executable commands.
;; :on-close — Required function (). Caller removes its controlled help View; normal etaf-help owns this automatically.
;;
;; Show DATA from etaf-help-data as a read-only searchable keyboard dialog.
;; ON-CLOSE is a zero-argument dismissal callback.  Descriptions are grouped
;; by source; wide windows use two columns, compact windows one scrolling
;; column.  `/` activates a native search field; descriptions never execute
;; commands.  Escape exits an edit first, then closes the dialog and restores
;; its opener.  Clicking the backdrop also closes help without activating the
;; background.  The minimum useful viewport is 48 columns by 18 rows; smaller
;; viewports clip deliberately without shrinking the font.  Loading etaf-ui
;; supplies this presentation for etaf-help automatically unless the caller
;; has already set etaf-help-view-function.  Applications need no help state
;; or extra mount.  Compose directly as (etaf-key-help :data snapshot
;; :on-close close) when owning a separate controlled dialog lifecycle.
;;
;;; Code:

;;;###autoload
(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf-shell")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-shell.el" dir))
                                (file-exists-p (expand-file-name "etaf-shell.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf)
(require 'etaf-ui)
(require 'etaf-app)
(require 'etaf-pane)
(require 'etaf-activity)
(require 'etaf-keys-palette)
(require 'etaf-jump)
(require 'etaf-help)
(require 'etaf-shell-key-help)

(etaf-keys-rebuild-base-maps)

(provide 'etaf-shell)
;;; etaf-shell.el ends here
