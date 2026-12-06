;;; etaf-keys.el --- Scoped compiled keymaps, regions, transient keys and palette -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; ETAF owns a single keyboard dispatch slot (`etaf--keys-alist') in each
;; mounted Runtime buffer, operating as a 4-state machine:
;;   - `navigation'  : compiled native Emacs keymap + structured binding table
;;                     for the active focus chain and scope boundary.
;;   - `editing'     : yields the slot to the active native input session map.
;;   - `passthrough' : composes raw terminal keys over extension key layers.
;;   - `transient'   : installed via `etaf-transient-begin' over the slot.
;;
;; All framework entry keys and policies come from `defcustom' options under
;; `etaf-keys'.  Text-property keymaps hold pointer events only; all keyboard
;; dispatch, help snapshots (`etaf-help') and conflict checks consume the same
;; compiled single source of truth.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'ebox)
(require 'etaf-reactive)
(require 'etaf-runtime)
(require 'etaf-error-boundary)
(require 'etaf-events)
(require 'etaf-regions)

(defvar etaf--current-runtime)
(defvar etaf--current-event)
(defvar etaf--runtimes)
(defvar etaf--help-state)
(declare-function etaf-help "etaf-help" (&optional runtime))
(declare-function etaf-palette "etaf-keys-palette" (&optional runtime))
(declare-function etaf-quick-jump "etaf-jump" (&optional region-only runtime))
(declare-function etaf-caret-toggle "etaf-jump" (&optional runtime))
(declare-function etaf--jump-cleanup "etaf-jump" (runtime))
(declare-function etaf--keys-normalize-item-actions "etaf-keys-cues" (runtime ref))
(declare-function etaf--keys-active-layer3-target "etaf-keys-cues" (runtime))
(declare-function etaf--keys-collect-number-targets "etaf-keys-cues" (runtime chain boundary-p))
(declare-function etaf--keys-run-region-direct "etaf-keys-cues" (runtime region-id))
(declare-function etaf--keys-run-number-item "etaf-keys-cues" (runtime ref mode))
(declare-function etaf--keys-run-layer3-action "etaf-keys-cues" (runtime ref digit))
(declare-function etaf--keys-cancel-flash-timer "etaf-keys-cues" (runtime))
(declare-function etaf--keys-publish-cues "etaf-keys-cues" (runtime))
(declare-function etaf--keys-clear-cue-flash "etaf-keys-cues" (runtime))
(declare-function etaf--keys-clear-cue-peek "etaf-keys-cues" (runtime))
(declare-function etaf--keys-delete-cue-overlays "etaf-keys-cues" (runtime))
(declare-function etaf--keys-sync-cue-overlay "etaf-keys-cues" (runtime))
(declare-function etaf--keys-trigger-cue-flash "etaf-keys-cues" (runtime &optional reason))
(declare-function etaf-item-actions-open-current "etaf-keys-cues" (&optional runtime))
(declare-function etaf-item-actions-close "etaf-keys-cues" (&optional runtime restore-focus))
(defvar etaf--keys-in-scroll-hook nil
  "Non-nil while `etaf--keys-after-flush' is running inside a scroll hook.")

;;;; Single-source user configuration

(defgroup etaf-keys nil
  "Everyday keyboard navigation, action slots and cue preferences for ETAF."
  :group 'applications)

(defgroup etaf-keys-advanced nil
  "Low-frequency keyboard tuning parameters for ETAF."
  :group 'etaf-keys)

(defun etaf--keys-set-option (symbol value)
  "Set custom option SYMBOL to VALUE and recompile mounted ETAF keymaps."
  (set-default symbol value)
  (when (and (eq symbol 'etaf-key-cue-mode) (boundp 'etaf--runtimes))
    (maphash (lambda (_ runtime)
               (when (etaf-runtime-mounted-p runtime)
                 (cond
                  ((and (memq value '(off hold))
                        (fboundp 'etaf--keys-clear-cue-flash))
                   (etaf--keys-clear-cue-flash runtime))
                  ((and (eq value 'flash)
                        (fboundp 'etaf--keys-trigger-cue-flash))
                   (etaf--keys-trigger-cue-flash runtime 'mode-change))
                  ((fboundp 'etaf--keys-sync-cue-overlay)
                   (etaf--keys-sync-cue-overlay runtime)))))
             etaf--runtimes))
  (when (fboundp 'etaf--keys-sync-all)
    (etaf--keys-sync-all)))

(defcustom etaf-key-standard-actions
  '((:refresh . "g")
    (:theme   . "T")
    (:search  . "/")
    (:close   . "q")
    (:palette . ":")
    (:actions . "."))
  "Default key sequences for standard semantic action slots in Host `:keys'.
Applications may declare semantic slots such as `(:refresh my-refresh \"刷新\")'
instead of hardcoding a key string.  Users can remap any slot globally here,
or override per-application bindings via `etaf-key-app-overrides'.
Setting a slot's value to nil disables its default key while keeping the
command reachable through `etaf-palette'."
  :type '(alist :key-type symbol
                :value-type (choice (const :tag "Unbound" nil) string))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-app-overrides nil
  "User key remapping rules applied across ETAF applications.
Alist of `(SCOPE . RULES)' where SCOPE is an application `:meta' `:app'
symbol (such as `etaf-ncm' or `etaf-rss') or `t' for all ETAF applications.
App-specific entries take precedence over `t'.

Each element of RULES is `(MATCH . NEW-KEY)' where:
- MATCH is a standard action slot keyword (e.g. `:refresh'), an original
  key sequence string (e.g. \"r\" or \"M-t\"), or a command symbol;
- NEW-KEY is a replacement `kbd' string or vector, or nil to unbind the
  entry while keeping it reachable via `etaf-palette'.

Overrides colliding with framework-reserved keys are ignored."
  :type '(alist :key-type (choice (const :tag "All apps" t) symbol)
                :value-type
                (alist :key-type (choice symbol string)
                       :value-type (choice (const :tag "Unbound" nil) string)))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-region-select "M-g"
  "Key sequence entering ETAF region selection, or nil to disable.
Change this when you prefer to keep Emacs's stock `M-g' prefix untouched."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-help-open "?"
  "Key sequence opening ETAF's read-only in-buffer key help, or nil."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-direction-scheme 'arrows
  "Direction scheme of the key layer: `arrows' or `vim'.
`arrows' uses physical arrow keys and leaves `h', `j', `k' and `l' to the
application.  `vim' additionally dispatches those letters as direction keys
according to `etaf-key-vim-conflict-policy' and
`etaf-key-direction-scheme-overrides'."
  :type '(choice (const :tag "Arrows" arrows)
                 (const :tag "Vim (h/j/k/l)" vim))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-direction-scheme-overrides nil
  "Per-application overrides for `etaf-direction-scheme'.
Alist of `(APP-ID . SCHEME)' where APP-ID matches the Runtime's `:meta'
`:app' symbol and SCHEME is `arrows' or `vim'."
  :type '(alist :key-type symbol
                :value-type (choice (const arrows) (const vim)))
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-vim-conflict-policy 'app-wins
  "How `vim' direction letters (`h/j/k/l') resolve conflicts with app `:keys'.
`app-wins' keeps conflicting application keys while non-conflicting letters
act as Vim directions (conflicts are annotated in help).
`fallback-arrows' degrades the whole conflicting Runtime back to `arrows'.
`vim-wins' gives `h/j/k/l' to Vim while shadowed app commands stay reachable
through `etaf-palette'.
`strict' rejects switching to `vim' when any active Runtime conflicts."
  :type '(choice (const :tag "App keys win per-key (default)" app-wins)
                 (const :tag "Fallback whole app to arrows" fallback-arrows)
                 (const :tag "Vim directions win" vim-wins)
                 (const :tag "Strict (refuse conflicting switch)" strict))
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-control-directions t
  "When non-nil, unbound `C-n', `C-p', `C-b' and `C-f' run `etaf-direction'.
Host `:keys' still take precedence over these non-reserved aliases, and
both modal and normal scopes route them through the same direction pipeline."
  :type 'boolean
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-boundary-policy 'release
  "Boundary crossing policy when directional navigation hits a region edge.
`release' (default) crosses into the adjacent region at a discrete control's
edge; `hold' stays inside the current region (cross explicitly with `M-g' or
`Tab')."
  :type '(choice (const :tag "Cross into adjacent region" release)
                 (const :tag "Hold inside current region" hold))
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-edit-submit "C-c C-c"
  "Default submission key sequence in ETAF in-place text inputs."
  :type 'string
  :group 'etaf-keys-advanced)

(defcustom etaf-key-edit-cancel "C-c C-k"
  "Default cancel-and-restore key sequence in ETAF in-place text inputs."
  :type 'string
  :group 'etaf-keys-advanced)

(defcustom etaf-key-cue-mode 'hold
  "Visual key-cue presentation mode across ETAF applications.
`hold' (default) keeps subtle Layer 1 region corner badges visible while hiding
Layer 2 `1..9' numbers and control badges at rest; holding a region direct key
reveals floating Layer 2 overlay cues and releasing hides them while keeping
region focus and all `1..9' shortcuts active.
`contextual' keeps subtle region cues and active-region interior cues visible,
flashing briefly on transitions.  `flash' hides all cues at rest and reveals
them briefly after switches.  `always' renders high-legibility cues
continuously.  `off' hides visual cues while keeping all key bindings active."
  :type '(choice (const :tag "Hold region key to peek (default, cleanest)" hold)
                 (const :tag "Contextual calm + transition flash" contextual)
                 (const :tag "Flash on switch only (expert)" flash)
                 (const :tag "Always clear (learning)" always)
                 (const :tag "Hidden (blind typing)" off))
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-cue-hold-initial 0.45
  "Initial peek duration in seconds when pressing a region key in `hold' mode.
Covers OS initial key-repeat delay so holding a region key transitions smoothly
into continuous repeat renewal; releasing early clears cues automatically."
  :type 'number
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-cue-hold-repeat 0.15
  "Release timeout in seconds during region-key repeat in `hold' mode.
Once key-repeat stops on key release, floating Layer 2 cues vanish after this
interval while focus and all active shortcuts remain ready."
  :type 'number
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-cue-flash-duration 0.5
  "Seconds that transition flash highlights stay active in `contextual' mode."
  :type 'number
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-cue-flash-hold 1.2
  "Seconds that cues remain visible after a switch in `flash' mode."
  :type 'number
  :set #'etaf--keys-set-option
  :group 'etaf-keys-advanced)

(defcustom etaf-key-region-direct t
  "When non-nil, regions declaring `:direct t' bind their `:key' directly.
Set to nil to restrict region jumping strictly to `etaf-key-region-select'."
  :type 'boolean
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-number-reuse t
  "When non-nil, reuse digits `1' through `9' for visible items in active scope."
  :type 'boolean
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-quick-jump "M-f"
  "Key sequence activating built-in scoped quick-jump hints, or nil to disable.
Non-reserved so applications binding this sequence keep precedence."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-quick-jump-alphabet "asdfghjklqwertyuiop"
  "Home-row-first alphabet used for prefix-free `etaf-quick-jump' hint codes."
  :type 'string
  :group 'etaf-keys-advanced)

(defcustom etaf-key-caret-toggle "C-c v"
  "Key sequence toggling pure-keyboard caret reading and text-selection mode.
Non-reserved so applications binding this sequence keep precedence."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-palette-open ":"
  "Key sequence opening `etaf-palette', or nil to disable.
Non-reserved so applications binding this sequence keep precedence."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-item-actions-open "."
  "Key sequence opening Layer 3 `:item-actions' on focus, or nil to disable.
Non-reserved so applications binding this sequence keep precedence."
  :type '(choice (const :tag "Disabled" nil) string)
  :set #'etaf--keys-set-option
  :group 'etaf-keys)

(defcustom etaf-key-focus-echo t
  "When non-nil, show a focused Host's `:help-echo' quietly in the echo area."
  :type 'boolean
  :group 'etaf-keys)

(defcustom etaf-key-auto-ascii-on-navigation t
  "When non-nil, switch back to ASCII input when returning to navigation state.
Deactivates Emacs's active input method and, when supported on macOS, asks the
system input source to switch back to English so single-letter navigation keys
are never swallowed by an active CJK IME.  Never switches OS input sources from
child frames, minibuffers, background buffers, or `passthrough' key state."
  :type 'boolean
  :group 'etaf-keys)

(defvar etaf-key-navigation-enter-hook nil
  "Hook run with `(RUNTIME)' when an ETAF Runtime enters `navigation' key state.")

(defvar etaf-palette-providers nil
  "List of functions contributing extra candidates to `etaf-palette'.
Each function receives RUNTIME and returns a list of
`(LABEL ANNOTATION FUNCTION)' candidate triples.")

;;;; Key constants and dynamic reserved set

(defvar-local etaf--keys-alist nil
  "Single emulation keymap slot owning the Runtime buffer's keyboard state.")
(put 'etaf--keys-alist 'permanent-local t)

(add-to-list 'emulation-mode-map-alists 'etaf--keys-alist)

(defconst etaf--keys-dismiss-events (list [escape])
  "Events dismissing the nearest `:on-dismiss' Host; `C-g' is never bound.")

(defconst etaf--keys-direction-events
  '(([left] . left) ([right] . right) ([up] . up) ([down] . down))
  "Physical arrow events mapped to direction symbols for `etaf-direction'.")

(defconst etaf--keys-control-direction-events
  '(([?\C-b] . left) ([?\C-f] . right) ([?\C-p] . up) ([?\C-n] . down))
  "Control direction aliases routed through `etaf-direction' when unbound.")

(defconst etaf--keys-edge-events
  '(([home] . nil) ([end] . t) ([?\M-<] . nil) ([?\M->] . t))
  "Edge navigation events: cdr t selects last stop, nil selects first.")

(defconst etaf--keys-vim-direction-events
  '(([?h] . left) ([?j] . down) ([?k] . up) ([?l] . right))
  "Optional Vim direction events mapped to direction symbols.")

(defconst etaf--keys-tab-events
  (list (vconcat (kbd "TAB")) (vconcat (kbd "<tab>"))
        (vconcat (kbd "S-TAB")) (vconcat (kbd "<backtab>")))
  "Events moving focus one tab stop in terminal or GUI encoding.")

(defconst etaf--keys-backtab-events
  (list (vconcat (kbd "S-TAB")) (vconcat (kbd "<backtab>")))
  "Tab events moving focus backward.")

(defconst etaf--keys-step-events
  `(([left] . (-1 . 0)) ([right] . (1 . 0)) ([up] . (0 . -1)) ([down] . (0 . 1))
    ([?\C-b] . (-1 . 0)) ([?\C-f] . (1 . 0)) ([?\C-p] . (0 . -1)) ([?\C-n] . (0 . 1)))
  "Events stepping a focused separator or slider with (DX . DY) cells.")

(defconst etaf--keys-toggle-roles
  '("checkbox" "switch" "radio" "menuitemcheckbox" "menuitemradio")
  "ARIA roles whose focused control toggles on unbound `SPC'.")

(defconst etaf--keys-page-down-events
  (list (vconcat (kbd "C-v")) (vconcat (kbd "<next>")) (vconcat (kbd "<kp-next>"))
        (vconcat (kbd "M-n")))
  "Default page-down events in non-boundary navigation state.")

(defconst etaf--keys-page-up-events
  (list (vconcat (kbd "M-v")) (vconcat (kbd "<prior>")) (vconcat (kbd "<kp-prior>"))
        (vconcat (kbd "M-p")) (vconcat (kbd "S-SPC"))
        (vconcat (kbd "<backspace>")) (vconcat (kbd "DEL")))
  "Default page-up events in non-boundary navigation state.")

(defconst etaf--keys-printing-events
  (mapcar #'vector (number-sequence ?\s ?~))
  "Single ASCII printing events.")

(defun etaf--keys-event (key)
  "Return the event vector of KEY, a `kbd' string or a key vector."
  (vconcat (if (stringp key) (kbd key) key)))

(defun etaf--keys-selector-event ()
  "Return the configured region selector event vector, or nil when disabled."
  (when (and (stringp etaf-key-region-select)
             (not (string-empty-p etaf-key-region-select)))
    (etaf--keys-event etaf-key-region-select)))

(defun etaf--keys-help-event ()
  "Return the configured key-help event vector, or nil when disabled."
  (when (and (stringp etaf-key-help-open)
             (not (string-empty-p etaf-key-help-open)))
    (etaf--keys-event etaf-key-help-open)))

(defun etaf--keys-reserved-events ()
  "Return the list of framework-reserved leading event vectors."
  (let ((sel (etaf--keys-selector-event))
        (hlp (etaf--keys-help-event)))
    (delq nil
          (append (list [escape] [?\C-g]
                        (and sel (> (length sel) 0) (vector (aref sel 0)))
                        (and hlp (> (length hlp) 0) (vector (aref hlp 0))))
                  etaf--keys-tab-events
                  (mapcar #'car etaf--keys-direction-events)))))

(defun etaf--keys-pointer-event-p (events)
  "Return non-nil when event vector EVENTS starts with a pointer/wheel event."
  (and (> (length events) 0)
       (symbolp (aref events 0))
       (string-match-p "mouse\\|wheel\\|drag" (symbol-name (aref events 0)))
       t))

(defun etaf--keys-prefix-p (prefix sequence)
  "Return non-nil when PREFIX is a proper prefix of SEQUENCE."
  (and (< (length prefix) (length sequence))
       (equal prefix (substring sequence 0 (length prefix)))))

(defun etaf--keys-overlap-p (a b)
  "Return non-nil when key vectors A and B are equal or prefix-conflict."
  (or (equal a b)
      (etaf--keys-prefix-p a b)
      (etaf--keys-prefix-p b a)))

;;;###autoload
(defun etaf-keymap-reserved-events (keymap)
  "Return the framework-reserved events bound at the top level of KEYMAP.
Escape, native `C-g', `Tab', physical arrows and the configured region
selector and help keys are framework-owned.  Return a list of event vectors
in binding order, or nil when KEYMAP is nil, not a keymap, or clean."
  (when (keymapp keymap)
    (let ((reserved (etaf--keys-reserved-events))
          conflicts)
      (map-keymap
       (lambda (event _binding)
         (let ((sequence (vector event)))
           (when (member sequence reserved)
             (push sequence conflicts))))
       keymap)
      (nreverse conflicts))))

;;;; Standard action slots, user overrides & validation

(defun etaf--keys-standard-slot-label (slot)
  "Return the default concise Chinese label for standard action SLOT, or nil."
  (pcase slot
    (:refresh "刷新")
    (:theme "切换主题")
    (:search "搜索")
    (:close "关闭")
    (:palette "命令面板")
    (:actions "条目动作")
    (_ (and (keywordp slot) (substring (symbol-name slot) 1)))))

(defun etaf--keys-override-matches-p (match raw-key base-ev fn)
  "Return non-nil when override MATCH targets entry (RAW-KEY BASE-EV FN)."
  (cond
   ((keywordp match) (eq raw-key match))
   ((symbolp match) (and (symbolp fn) (eq fn match)))
   ((or (stringp match) (vectorp match))
    (and base-ev (equal (etaf--keys-event match) base-ev)))
   (t nil)))

(defun etaf--keys-find-override (runtime raw-key base-ev fn)
  "Look up a user override `(FOUND . NEW-KEY)' for entry in RUNTIME.
Checks app-specific rules under `etaf-key-app-overrides' before global `t'."
  (when etaf-key-app-overrides
    (let* ((meta (and runtime (etaf-runtime-meta-snapshot runtime)))
           (app (plist-get meta :app))
           (scopes (delq nil (list (and app (assq app etaf-key-app-overrides))
                                   (assq t etaf-key-app-overrides))))
           result)
      (catch 'hit
        (dolist (scope scopes)
          (dolist (rule (cdr scope))
            (when (and (consp rule)
                       (etaf--keys-override-matches-p (car rule) raw-key base-ev fn))
              (setq result (cons t (cdr rule)))
              (throw 'hit nil)))))
      result)))

(defun etaf--keys-resolve-entry-key (runtime entry)
  "Resolve effective key sequence string/vector for `:keys' ENTRY in RUNTIME.
Resolves standard semantic keyword slots through `etaf-key-standard-actions'
and applies matching rules from `etaf-key-app-overrides'.  Returns nil when
the entry is explicitly unbound (still reachable via `etaf-palette')."
  (let* ((raw-key (car entry))
         (fn (nth 1 entry))
         (base-key (if (keywordp raw-key)
                       (cdr (assq raw-key etaf-key-standard-actions))
                     raw-key))
         (base-ev (and (or (stringp base-key) (vectorp base-key))
                       (let ((ev (etaf--keys-event base-key)))
                         (and (> (length ev) 0) ev))))
         (override (etaf--keys-find-override runtime raw-key base-ev fn))
         (reserved (etaf--keys-reserved-events)))
    (if override
        (let ((new-key (cdr override)))
          (cond
           ((null new-key) nil)
           ((or (stringp new-key) (vectorp new-key))
            (let ((ev (etaf--keys-event new-key)))
              (if (and (> (length ev) 0)
                       (not (member (vector (aref ev 0)) reserved)))
                  new-key
                base-key)))
           (t base-key)))
      (when (and base-ev (not (member (vector (aref base-ev 0)) reserved)))
        base-key))))

(defun etaf--keys-validate (keys)
  "Signal `etaf-renderer-error' unless KEYS is a valid `:keys' value.
Allows multi-key sequences (including printing-key prefixes such as `g g')
and standard semantic action slot keywords (e.g. `:refresh', `:theme',
`:search', `:close') while rejecting malformed entries, reserved leading
keys, duplicate keys and prefix collisions within the same `:keys' list."
  (unless (proper-list-p keys)
    (signal 'etaf-renderer-error
            (list ":keys must be a list of (KEY COMMAND [LABEL])")))
  (let ((reserved (etaf--keys-reserved-events))
        seen
        seen-slots)
    (dolist (entry keys)
      (unless (and (proper-list-p entry) (<= 2 (length entry) 4)
                   (or (stringp (car entry))
                       (vectorp (car entry))
                       (keywordp (car entry)))
                   (functionp (nth 1 entry))
                   (or (null (nth 2 entry)) (stringp (nth 2 entry)))
                   (or (< (length entry) 4)
                       (null (nth 3 entry))
                       (symbolp (nth 3 entry))
                       (stringp (nth 3 entry))))
        (signal 'etaf-renderer-error
                (list (format ":keys entry must be (KEY COMMAND [LABEL [TARGET-REF]]): %S" entry))))
      (let* ((raw-key (car entry))
             (eff-key (if (keywordp raw-key)
                          (progn
                            (when (memq raw-key seen-slots)
                              (signal 'etaf-renderer-error
                                      (list (format ":keys binds duplicate action slot %S in the same scope"
                                                    raw-key))))
                            (push raw-key seen-slots)
                            (cdr (assq raw-key etaf-key-standard-actions)))
                        raw-key)))
        (when (or (not (keywordp raw-key)) eff-key)
          (let ((events (etaf--keys-event eff-key)))
            (when (= (length events) 0)
              (signal 'etaf-renderer-error
                      (list (format ":keys entry binds no key: %S" entry))))
            (when (member (vector (aref events 0)) reserved)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s binds a framework-reserved key"
                                    (key-description events)))))
            (when (member events seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys binds duplicate key %s in the same scope"
                                    (key-description events)))))
            (when (cl-some (lambda (other)
                             (or (etaf--keys-prefix-p other events)
                                 (etaf--keys-prefix-p events other)))
                           seen)
              (signal 'etaf-renderer-error
                      (list (format ":keys sequence %s conflicts with a prefix binding"
                                    (key-description events)))))
            (push events seen))))))
  keys)

(defun etaf--keys-register (runtime _keys)
  "Invalidate RUNTIME's compiled keymap cache after a Host commits `:keys'."
  (when runtime
    (setf (etaf-runtime-key-cache-sig runtime) nil)))

;;;; Shared parent fallback maps (O(1) boundary guard & canvas defaults)

(defun etaf--keys-lower-buffer-binding (event)
  "Return non-nil when a non-global buffer map below ETAF binds EVENT.
Checks remaining `emulation-mode-map-alists', minor-mode maps and
`current-local-map', while excluding `current-global-map'."
  (let* ((emulation-mode-map-alists
          (cdr (memq 'etaf--keys-alist emulation-mode-map-alists)))
         (global (current-global-map)))
    (cl-some (lambda (m)
               (unless (eq m global)
                 (let ((hit (lookup-key m event t)))
                   (and hit (not (numberp hit))))))
             (current-active-maps nil nil))))

(defconst etaf--keys-boundary-guard-map
  (let ((map (make-sparse-keymap)))
    ;; Inside a modal or local scope boundary, any ASCII printing key not
    ;; bound (nor used as a prefix) in the child map is swallowed cleanly.
    (dolist (event etaf--keys-printing-events)
      (define-key map event #'ignore))
    map)
  "Shared immutable parent map isolating unbound printing keys in scope walls.")

(defun etaf--keys-make-fallback-item (event default-cmd)
  "Return a menu-item running DEFAULT-CMD unless a lower buffer map binds EVENT."
  (list 'menu-item "" nil
        :filter (lambda (_binding)
                  (unless (etaf--keys-lower-buffer-binding event)
                    default-cmd))))

(defun etaf--keys-canvas-default-command (event)
  "Return the non-boundary canvas fallback command for EVENT, or nil."
  (cond
   ((equal event [32]) #'ebox-scroll-page-down)
   ((equal event [?n]) #'ebox-scroll-down)
   ((equal event [?p]) #'ebox-scroll-up)
   ((equal event [?q]) #'quit-window)
   ((member event etaf--keys-page-down-events) #'ebox-scroll-page-down)
   ((member event etaf--keys-page-up-events) #'ebox-scroll-page-up)
   ((member event etaf--keys-printing-events) #'undefined)
   (t nil)))

(defconst etaf--keys-canvas-fallback-map
  (let ((map (make-sparse-keymap)))
    ;; Non-boundary canvas defaults stay strictly below Host `:keys',
    ;; extension key layers and buffer-local major mode maps.
    (dolist (event (append etaf--keys-printing-events
                           etaf--keys-page-down-events
                           etaf--keys-page-up-events))
      (when-let* ((cmd (etaf--keys-canvas-default-command event)))
        (define-key map event (etaf--keys-make-fallback-item event cmd))))
    map)
  "Shared immutable parent map supplying canvas defaults below local maps.")

;;;; Runtime scope & Host chain helpers

(defun etaf--keys-props (runtime ref)
  "Return RUNTIME's committed semantic props of Host REF without copying."
  (let ((seg (etaf--runtime-host-seg runtime ref)))
    (and seg (etaf--host-props (etaf--seg-data seg)))))

(defun etaf--keys-boundary-p (runtime ref)
  "Return non-nil when REF bounds keyboard operation in RUNTIME."
  (let ((props (etaf--keys-props runtime ref)))
    (memq (plist-get props :focus-scope) '(local modal))))

(defun etaf--keys-chain (runtime &optional from)
  "Return RUNTIME's active Host chain from FROM or its key entry outward.
Local boundaries follow real focus even when point moves elsewhere.
Outside one, focus answers while point lies inside it, else point answers.
A visible `:focus-scope modal' Host not containing the start node replaces it."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (mount (and (buffer-live-p buffer) (ebox-buffer-mount buffer)))
         (scope (and mount (ebox-focus-scope buffer)))
         (focus (and mount (ebox-focused-node buffer)))
         (focus-ref (and focus (etaf-runtime-node-host-ref runtime focus)))
         (local (and focus-ref
                     (cl-some (lambda (ref)
                                (eq (plist-get (etaf--keys-props runtime ref)
                                               :focus-scope)
                                    'local))
                              (cons focus-ref
                                    (etaf-runtime-host-ancestor-refs runtime focus-ref)))))
         (here (and mount (null from) (not local)
                    (with-current-buffer buffer (ebox-node-at (point) buffer))))
         (node (or (and from (etaf-runtime-host-node runtime from))
                   (if (and focus (or local (null here) (eq here focus)
                                      (ebox-node-ancestor-p focus here)))
                       focus
                     (or here focus))
                   scope))
         (node (if (and node scope
                        (or (eq node scope) (ebox-node-ancestor-p scope node)))
                   node
                 scope))
         (ref (and node (etaf-runtime-node-host-ref runtime node)))
         chain)
    (when ref
      (catch 'done
        (dolist (each (cons ref (etaf-runtime-host-ancestor-refs runtime ref)))
          (push each chain)
          (when (etaf--keys-boundary-p runtime each)
            (throw 'done nil)))))
    (nreverse chain)))

(defun etaf--keys-scope-root (runtime &optional from)
  "Return the keyboard navigation root of RUNTIME from FROM or its key entry."
  (let ((buffer (etaf-runtime-buffer runtime)))
    (when (and (buffer-live-p buffer) (ebox-buffer-mount buffer))
      (with-current-buffer buffer
        (let ((ref (car (last (etaf--keys-chain runtime from)))))
          (if (etaf--keys-boundary-p runtime ref)
              (etaf-runtime-host-node runtime ref)
            (ebox-focus-scope (current-buffer))))))))

(defun etaf--keys-scope-stops (runtime)
  "Return RUNTIME's engine-ordered stops within its keyboard scope."
  (let ((root (etaf--keys-scope-root runtime)))
    (when root
      (cl-remove-if-not
       (lambda (node) (or (eq root node) (ebox-node-ancestor-p root node)))
       (ebox-focus-stops (etaf-runtime-buffer runtime))))))

(defun etaf--keys-entries (runtime chain)
  "Return the effective ((REF . ENTRY) ...) of CHAIN in RUNTIME, nearest first."
  (let (seen result)
    (dolist (ref chain)
      (let ((props (etaf--keys-props runtime ref)))
        (unless (plist-get props :disabled)
          (dolist (entry (plist-get props :keys))
            (when-let* ((eff-key (etaf--keys-resolve-entry-key runtime entry))
                        (event (etaf--keys-event eff-key)))
              (unless (member event seen)
                (push event seen)
                (push (cons ref entry) result)))))))
    (nreverse result)))

(defun etaf--keys-dismiss-ref (runtime chain)
  "Return the nearest enabled Host in CHAIN with an `:on-dismiss' handler."
  (cl-find-if (lambda (ref)
                (let ((props (etaf--keys-props runtime ref)))
                  (and (functionp (plist-get props :on-dismiss))
                       (not (plist-get props :disabled)))))
              chain))

(defun etaf--keys-activation-ref (runtime chain)
  "Return the nearest Host in CHAIN that a RUNTIME activation would press."
  (catch 'found
    (dolist (ref chain)
      (let ((props (etaf--keys-props runtime ref)))
        (cond
         ((plist-get props :disabled) (throw 'found nil))
         ((etaf--event-handler runtime ref 'press) (throw 'found ref))
         ((etaf--interaction-boundary-p props) (throw 'found nil)))))
    nil))

(defun etaf--keys-toggle-activation-ref (runtime chain)
  "Return the nearest toggle-role control in CHAIN that unbound SPC activates."
  (when-let* ((ref (etaf--keys-activation-ref runtime chain))
              (props (etaf--keys-props runtime ref))
              (role (plist-get props :role)))
    (let ((name (if (symbolp role) (symbol-name role) (format "%s" role))))
      (when (member name etaf--keys-toggle-roles)
        ref))))

(defun etaf--keys-step-ref (runtime event)
  "Return the focused separator or slider that EVENT steps, or nil."
  (when-let* ((step (cdr (assoc event etaf--keys-step-events)))
              (node (ebox-focused-node (etaf-runtime-buffer runtime)))
              (ref (etaf-runtime-node-host-ref runtime node))
              (props (etaf--keys-props runtime ref)))
    (let ((role (format "%s" (plist-get props :role)))
          (orientation (format "%s" (plist-get props :aria-orientation))))
      (and (member role '("separator" "slider"))
           (functionp (plist-get props :on-drag))
           (not (plist-get props :disabled))
           (cond ((equal orientation "vertical") (/= (car step) 0))
                 ((equal orientation "horizontal") (/= (cdr step) 0))
                 (t t))
           ref))))

(defun etaf--keys-pointer-ref (runtime)
  "Return the Host under the pointer event being looked up in RUNTIME, or nil."
  (let ((event last-input-event))
    (when (and (consp event) (consp (cdr event)) (consp (event-start event)))
      (let* ((position (event-start event))
             (window (posn-window position))
             (point (posn-point position))
             (buffer (etaf-runtime-buffer runtime)))
        (when (and (windowp window) (eq (window-buffer window) buffer)
                   (integer-or-marker-p point))
          (when-let* ((node (ebox-node-at point buffer)))
            (etaf-runtime-node-host-ref runtime node)))))))

(defun etaf--keys-source-name (runtime ref)
  "Return REF's readable name in RUNTIME, or nil."
  (when-let* ((props (etaf--keys-props runtime ref)))
    (let ((label (plist-get props :aria-label)))
      (cond ((and label (not (string-empty-p (format "%s" label))))
             (format "%s" label))
            ((symbolp ref) (format "%s" ref))))))

;;;; Weak-reference command wrappers (no Runtime retention in `this-command')

(defun etaf--keys-run (runtime ref command)
  "Run key COMMAND for Host REF in RUNTIME like a keymap binding.
No batch surrounds COMMAND, so it sees each of its writes published."
  (unless (etaf-runtime-mounted-p runtime)
    (user-error "The ETAF Runtime is no longer mounted"))
  (when (symbolp command) (setq this-command command))
  (let ((etaf--current-runtime runtime)
        (etaf--current-event (list :runtime runtime :host-ref ref
                                   :kind 'key :payload nil)))
    (etaf-runtime-event-begin runtime)
    (unwind-protect
        (let ((boundary (etaf--boundary-for-host runtime ref)))
          (if boundary
              (condition-case err
                  (if (commandp command)
                      (call-interactively command)
                    (funcall command))
                (error
                 (etaf-call-with-batch
                  (lambda () (etaf--boundary-trip boundary err 'event)))
                 nil))
            (if (commandp command)
                (call-interactively command)
              (funcall command))))
      (etaf-runtime-event-end runtime))))

(defun etaf--keys-callable (references kind)
  "Return a KIND command referring only weakly to its mounted owners."
  (lambda ()
    (interactive)
    (let ((runtime (gethash 'runtime references))
          (ref (gethash 'ref references))
          (argument (gethash 'argument references)))
      (unless (and runtime (etaf-runtime-mounted-p runtime))
        (user-error "The ETAF Runtime is no longer mounted"))
      (pcase kind
        ('command
         (unless (and ref argument)
           (user-error "The ETAF key binding is no longer available"))
         (etaf--keys-run runtime ref argument))
        ('layer
         (unless argument
           (user-error "The ETAF extension key binding is no longer available"))
         (etaf--keys-run runtime nil argument))
        ('dismiss (etaf-dispatch-event runtime ref 'dismiss))
        ('runtime-dismiss
         (when-let* ((handler (etaf-runtime-dismiss-handler runtime)))
           (etaf--keys-run runtime nil handler)))
        ('direction (etaf-direction argument runtime))
        ('tab (if argument (etaf-focus-previous runtime) (etaf-focus-next runtime)))
        ('edge (ebox-focus-edge argument (etaf-runtime-buffer runtime)
                                (etaf--keys-scope-root runtime)))
        ('step (etaf-drag-step runtime ref (car argument) (cdr argument)))
        ('region-direct
         (etaf--keys-run-region-direct runtime argument))
        ('number-item
         (etaf--keys-run-number-item runtime ref argument))
        ('layer3-action
         (etaf--keys-run-layer3-action runtime ref argument))
        ('layer3-close
         (etaf-item-actions-close runtime t))))))

(defun etaf--keys-command (runtime kind &optional ref argument)
  "Return a short named KIND command symbol without retaining RUNTIME."
  (let ((references (make-hash-table :test 'eq :weakness 'value :size 3)))
    (puthash 'runtime runtime references)
    (puthash 'ref ref references)
    (puthash 'argument argument references)
    (let ((command (make-symbol (format "etaf-key-%s" kind))))
      (fset command (etaf--keys-callable references kind))
      (when (eq kind 'region-direct)
        (put command 'etaf--region-direct-id argument))
      command)))

;;;; Direction scheme & Vim conflict resolution

(defun etaf--direction-vim-conflicts (runtime)
  "Return Vim-scheme conflict plists in RUNTIME.
Each plist carries `:char', `:event', `:kind' (`host-key' or `region-key'),
`:owner' and `:reason'."
  (let ((letters (mapcar (lambda (pair) (aref (car pair) 0))
                         etaf--keys-vim-direction-events))
        conflicts)
    (when (> (hash-table-count (etaf-runtime-key-hosts runtime)) 0)
      (etaf--walk-hosts
       runtime
       (lambda (seg)
         (let* ((host (etaf--seg-data seg))
                (href (etaf--host-ref host)))
           (dolist (binding (plist-get (etaf--host-props host) :keys))
             (when-let* ((eff (etaf--keys-resolve-entry-key runtime binding)))
               (let ((events (etaf--keys-event eff)))
                 (when (and (> (length events) 0)
                            (memq (aref events 0) letters))
                   (push (list :char (aref events 0)
                               :event events
                               :kind 'host-key
                               :owner href
                               :label (nth 2 binding)
                               :reason (format "Host %s binds %s"
                                               href (key-description events)))
                         conflicts)))))))))
    (dolist (region (etaf--regions-collect runtime))
      (let ((char (etaf--regions-key-char (plist-get region :key))))
        (when (and char (memq char letters))
          (push (list :char char
                      :event (vector char)
                      :kind 'region-key
                      :owner (plist-get region :id)
                      :reason (format "region %s uses hint %c"
                                      (plist-get region :id) char))
                conflicts))))
    (nreverse conflicts)))

(defun etaf--runtime-requested-scheme (runtime)
  "Return the configured direction scheme for RUNTIME before conflict fallback."
  (let* ((meta (and runtime (etaf-runtime-meta-snapshot runtime)))
         (app (plist-get meta :app))
         (override (and app (assq app etaf-key-direction-scheme-overrides))))
    (if (and override (memq (cdr override) '(arrows vim)))
        (cdr override)
      etaf-direction-scheme)))

(defun etaf--runtime-direction-scheme (runtime)
  "Return RUNTIME's effective direction scheme (`arrows' or `vim').
Under `fallback-arrows' policy, a Runtime with Vim letter conflicts degrades
cleanly to `arrows' instead of failing to mount."
  (let ((requested (etaf--runtime-requested-scheme runtime)))
    (if (and (eq requested 'vim)
             (eq etaf-key-vim-conflict-policy 'fallback-arrows)
             runtime (etaf-runtime-mounted-p runtime)
             (etaf--direction-vim-conflicts runtime))
        'arrows
      requested)))

;;;; Compiled effective keymap & structured binding table

(defun etaf--keys-conflicts-in-set-p (event bound-set)
  "Return non-nil when EVENT equals or prefix-conflicts with any key in BOUND-SET."
  (cl-some (lambda (other) (etaf--keys-overlap-p event other)) bound-set))

(defun etaf--keys-compile-layers-map (runtime)
  "Compile RUNTIME's extension key layers into a sparse keymap."
  (let ((map (make-sparse-keymap))
        (bound nil))
    (dolist (pair (etaf-runtime-key-layers runtime))
      (dolist (entry (plist-get (cdr pair) :entries))
        (let ((event (car entry))
              (cmd (nth 1 entry)))
          (unless (etaf--keys-conflicts-in-set-p event bound)
            (push event bound)
            (define-key map event (etaf--keys-command runtime 'layer nil cmd))))))
    map))

(defun etaf--keys-collect-pointer-events (runtime)
  "Return all distinct pointer/wheel events declared by Hosts in RUNTIME."
  (let ((table (etaf-runtime-key-hosts runtime))
        events)
    (when (> (hash-table-count table) 0)
      (maphash
       (lambda (_ref seg)
         (dolist (binding (plist-get (etaf--host-props (etaf--seg-data seg)) :keys))
           (when-let* ((eff (etaf--keys-resolve-entry-key runtime binding)))
             (let ((ev (etaf--keys-event eff)))
               (when (and (etaf--keys-pointer-event-p ev)
                          (not (member ev events)))
                 (push ev events))))))
       table))
    (nreverse events)))

(defun etaf--keys-collect-subhost-events (runtime root-chain)
  "Return keyboard events declared by Hosts outside ROOT-CHAIN in RUNTIME."
  (let ((table (etaf-runtime-key-hosts runtime))
        events)
    (when (> (hash-table-count table) 0)
      (maphash
       (lambda (ref seg)
         (unless (member ref root-chain)
           (dolist (binding (plist-get (etaf--host-props (etaf--seg-data seg)) :keys))
             (when-let* ((eff (etaf--keys-resolve-entry-key runtime binding)))
               (let ((ev (etaf--keys-event eff)))
                 (when (and (not (etaf--keys-pointer-event-p ev))
                            (not (member ev events)))
                   (push ev events)))))))
       table))
    (nreverse events)))

(defun etaf--keys-pointer-resolve (runtime event)
  "Resolve pointer EVENT at pointer position in RUNTIME."
  (when (and (etaf-runtime-mounted-p runtime)
             (eq (etaf-runtime-key-state runtime) 'navigation))
    (let* ((chain (etaf--keys-chain runtime (etaf--keys-pointer-ref runtime)))
           (found (cl-find event (etaf--keys-entries runtime chain)
                           :key (lambda (item)
                                  (when-let* ((eff (etaf--keys-resolve-entry-key
                                                    runtime (cdr item))))
                                    (etaf--keys-event eff)))
                           :test #'equal)))
      (when found
        (etaf--keys-command runtime 'command (car found) (nth 2 found))))))

(defun etaf--keys-point-resolve (runtime event static-cmd)
  "Resolve keyboard EVENT across non-boundary sibling panes in RUNTIME.
STATIC-CMD is the pre-compiled command for the active focus chain, used
immediately when point still lies within the focused node."
  (when (and (etaf-runtime-mounted-p runtime)
             (eq (etaf-runtime-key-state runtime) 'navigation))
    (let* ((buffer (etaf-runtime-buffer runtime))
           (mount (and (buffer-live-p buffer) (ebox-buffer-mount buffer)))
           (focus (and mount (ebox-focused-node buffer)))
           (here (and mount (with-current-buffer buffer (ebox-node-at (point) buffer))))
           (on-focus (and focus (or (null here) (eq here focus)
                                    (ebox-node-ancestor-p focus here)))))
      (if on-focus
          (or static-cmd
              (unless (etaf--keys-lower-buffer-binding event)
                (etaf--keys-canvas-default-command event)))
        (let* ((chain (etaf--keys-chain runtime))
               (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain)))))
               (found (cl-find event (etaf--keys-entries runtime chain)
                               :key (lambda (item)
                                      (when-let* ((eff (etaf--keys-resolve-entry-key
                                                        runtime (cdr item))))
                                        (etaf--keys-event eff)))
                               :test #'equal))
               (return-p (member event '([13] [return])))
               (pressed (and return-p (etaf--keys-activation-ref runtime chain))))
          (cond
           ((and found pressed
                 (< (cl-position pressed chain) (cl-position (car found) chain)))
            #'etaf-activate)
           (found (etaf--keys-command runtime 'command (car found) (nth 2 found)))
           (return-p #'etaf-activate)
           ((and (equal event [32]) (etaf--keys-toggle-activation-ref runtime chain))
            #'etaf-activate)
           ((and boundary-p (member event etaf--keys-printing-events))
            #'ignore)
           (t (unless (etaf--keys-lower-buffer-binding event)
                (etaf--keys-canvas-default-command event)))))))))

(defun etaf--keys-framework-table-entries (runtime eff-scheme)
  "Return structured framework navigation help entries derived from config."
  (let* ((sel (and (stringp etaf-key-region-select)
                   (not (string-empty-p etaf-key-region-select))
                   etaf-key-region-select))
         (hlp (and (stringp etaf-key-help-open)
                   (not (string-empty-p etaf-key-help-open))
                   etaf-key-help-open))
         (qj (and (stringp etaf-key-quick-jump)
                  (not (string-empty-p etaf-key-quick-jump))
                  etaf-key-quick-jump))
         (ct (and (stringp etaf-key-caret-toggle)
                  (not (string-empty-p etaf-key-caret-toggle))
                  etaf-key-caret-toggle))
         (pal (and (stringp etaf-key-palette-open)
                   (not (string-empty-p etaf-key-palette-open))
                   etaf-key-palette-open))
         (act (and (stringp etaf-key-item-actions-open)
                   (not (string-empty-p etaf-key-item-actions-open))
                   etaf-key-item-actions-open))
         (requested (etaf--runtime-requested-scheme runtime))
         (rows (append
                '(("Tab" . "下一个控件")
                  ("Shift+Tab" . "上一个控件")
                  ("← ↑ ↓ →" . "方向导航"))
                (when etaf-key-control-directions
                  '(("C-n / C-p / C-b / C-f" . "方向导航（无业务键覆盖时）")))
                (cond
                 ((eq eff-scheme 'vim)
                  (list (cons "h j k l"
                              (pcase etaf-key-vim-conflict-policy
                                ('app-wins "Vim 方向导航（冲突字母归应用）")
                                ('vim-wins "Vim 方向导航（优先于应用）")
                                (_ "Vim 方向导航")))))
                 ((and (eq requested 'vim) (eq eff-scheme 'arrows))
                  '(("h j k l" . "Vim 方向已自动回退为方向键（当前应用存在冲突）"))))
                (when sel (list (cons sel "选择区域")))
                (when act (list (cons act "展开当前条目动作")))
                (when qj (list (cons qj "快捷跳转标签（C-u 仅当前区）")))
                (when ct (list (cons ct "选字复制模式")))
                '(("RET" . "激活当前控件")
                  ("Esc" . "退出当前一层"))
                (when hlp (list (cons hlp "查看快捷键")))
                (when (eq etaf-key-boundary-policy 'hold)
                  '(("边界策略" . "保守停留（不自动跨区）")))
                (list (cons (if pal
                                (format "%s / M-x etaf-palette" pal)
                              "M-x etaf-palette")
                            "命令面板（按名称执行）")))))
    (mapcar (lambda (pair)
              (list :key (car pair) :label (cdr pair)
                    :source "ETAF" :kind 'framework))
            rows)))

(defun etaf--keys-compile-navigation (runtime)
  "Compile RUNTIME's active navigation scope into (KEYMAP . TABLE-PLIST).
KEYMAP is a native Emacs keymap for `etaf--keys-alist'; TABLE-PLIST is the
single source of truth for `etaf-help', `etaf-keys-effective-bindings', and
dynamic visual key cues."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (chain (etaf--keys-chain runtime))
         (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain)))))
         (map (make-sparse-keymap))
         (bound nil)
         (app-entries nil)
         (ext-entries nil)
         (region-direct-entries nil)
         (number-entries nil)
         (layer3-entries nil)
         (vim-conflicts nil)
         (eff-scheme (etaf--runtime-direction-scheme runtime))
         (title (or (and chain (etaf--keys-source-name runtime (car (last chain))))
                    (string-trim (buffer-name buffer) "[ *]+" "[ *]+")))
         (pressed-ref (etaf--keys-activation-ref runtime chain))
         (toggle-ref (etaf--keys-toggle-activation-ref runtime chain))
         (layer3-ref (etaf--keys-active-layer3-target runtime))
         (layer3-actions (and layer3-ref
                              (etaf--keys-normalize-item-actions runtime layer3-ref)))
         (sel-ev (etaf--keys-selector-event))
         (hlp-ev (etaf--keys-help-event)))
    (cl-labels
        ((bind-key (ev cmd)
           (unless (etaf--keys-conflicts-in-set-p ev bound)
             (push ev bound)
             (define-key map ev cmd)
             t)))
      ;; 1. Framework reserved entries (highest precedence).
      (when sel-ev
        (bind-key sel-ev #'etaf-region-select))
      (when hlp-ev
        (bind-key hlp-ev #'etaf-help))
      (let ((dismiss-ref (etaf--keys-dismiss-ref runtime chain)))
        (dolist (ev etaf--keys-dismiss-events)
          (cond
           (layer3-ref
            (bind-key ev (etaf--keys-command runtime 'layer3-close)))
           (dismiss-ref
            (bind-key ev (etaf--keys-command runtime 'dismiss dismiss-ref)))
           (boundary-p
            (bind-key ev #'ignore))
           ((functionp (etaf-runtime-dismiss-handler runtime))
            (bind-key ev (etaf--keys-command runtime 'runtime-dismiss))))))
      (dolist (pair etaf--keys-direction-events)
        (bind-key (car pair)
                  (etaf--keys-command runtime 'direction nil (cdr pair))))
      (dolist (ev etaf--keys-tab-events)
        (bind-key ev (etaf--keys-command
                      runtime 'tab nil
                      (and (member ev etaf--keys-backtab-events) t))))

      ;; 1.5. Active Layer 3 item-actions strip takes priority for 1-9 and its own keys.
      (when (and layer3-ref layer3-actions)
        (dolist (action layer3-actions)
          (let* ((digit (plist-get action :digit))
                 (d-ev (vector (+ ?0 digit)))
                 (k-str (plist-get action :key))
                 (k-ev (and k-str (etaf--keys-event k-str)))
                 (cmd (etaf--keys-command runtime 'layer3-action layer3-ref digit)))
            (when (bind-key d-ev cmd)
              (push (list :key (number-to-string digit)
                          :events d-ev
                          :digit digit
                          :label (plist-get action :label)
                          :source "条目动作"
                          :ref layer3-ref
                          :kind 'layer3)
                    layer3-entries))
            (when (and k-ev (> (length k-ev) 0))
              (bind-key k-ev cmd)))))

      ;; 2. Under `vim-wins', bind Vim letters ahead of Host `:keys'.
      (when (and (eq eff-scheme 'vim)
                 (eq etaf-key-vim-conflict-policy 'vim-wins))
        (dolist (pair etaf--keys-vim-direction-events)
          (bind-key (car pair)
                    (etaf--keys-command runtime 'direction nil (cdr pair)))))

      ;; 3. Scoped Host `:keys' (nearest first; RET respects nearer `:on-press').
      (let ((vim-events (mapcar #'car etaf--keys-vim-direction-events)))
        (dolist (ref chain)
          (let ((props (etaf--keys-props runtime ref))
                (source (or (etaf--keys-source-name runtime ref) title)))
            (unless (plist-get props :disabled)
              (dolist (entry (plist-get props :keys))
                (when-let* ((eff-key (etaf--keys-resolve-entry-key runtime entry)))
                  (let* ((ev (etaf--keys-event eff-key))
                         (fn (nth 1 entry))
                         (label (or (nth 2 entry)
                                    (and (keywordp (car entry))
                                         (etaf--keys-standard-slot-label (car entry)))))
                         (target-ref (nth 3 entry))
                         (return-p (member ev '([13] [return])))
                         (nearer-press (and return-p pressed-ref
                                            (< (cl-position pressed-ref chain)
                                               (cl-position ref chain)))))
                    (cond
                     ((etaf--keys-pointer-event-p ev)
                      ;; Pointer/wheel bindings are wired dynamically below.
                      nil)
                     (nearer-press
                      (bind-key ev #'etaf-activate))
                     ((not (etaf--keys-conflicts-in-set-p ev bound))
                      (bind-key ev (etaf--keys-command runtime 'command ref fn))
                      (let ((vim-note (and (eq eff-scheme 'vim)
                                           (> (length ev) 0)
                                           (member (vector (aref ev 0)) vim-events)
                                           "覆盖 Vim 方向")))
                        (when vim-note (push (key-description ev) vim-conflicts))
                        (push (list :key (key-description ev)
                                    :events ev
                                    :label label
                                    :source source
                                    :ref ref
                                    :target target-ref
                                    :kind (if (eq ref (car (last chain)))
                                              'application 'region)
                                    :conflict-note vim-note)
                              app-entries)))
                     (t
                      ;; Record shadowed entry for introspection.
                      (when label
                        (push (list :key (key-description ev)
                                    :events ev
                                    :label label
                                    :source source
                                    :ref ref
                                    :target target-ref
                                    :kind (if (eq ref (car (last chain)))
                                              'application 'region)
                                    :shadowed-by
                                    (if (and (eq eff-scheme 'vim)
                                             (eq etaf-key-vim-conflict-policy 'vim-wins)
                                             (member ev vim-events))
                                        "Vim 方向"
                                      "更近作用域"))
                              app-entries)))))))))))

      ;; 3.2. Direct single-letter region switching (`:region (:direct t :key ...)').
      (when etaf-key-region-direct
        (dolist (reg (etaf--regions-direct-in-scope runtime))
          (when-let* ((ch (etaf--regions-key-char (plist-get reg :key))))
            (let* ((ev (vector ch))
                   (reg-id (plist-get reg :id))
                   (label (etaf--regions-label reg)))
              (if (bind-key ev (etaf--keys-command runtime 'region-direct nil reg-id))
                  (push (list :key (char-to-string ch)
                              :events ev
                              :id reg-id
                              :ref (plist-get reg :ref)
                              :label (format "切换至「%s」" label)
                              :region-label label
                              :source title
                              :kind 'region-direct)
                        region-direct-entries)
                (let* ((blocker (cl-find-if
                                 (lambda (e)
                                   (and (not (plist-get e :shadowed-by))
                                        (let ((eev (plist-get e :events)))
                                          (and eev (etaf--keys-overlap-p ev eev)))))
                                 app-entries))
                       (owner (or (and blocker
                                       (or (plist-get blocker :label)
                                           (plist-get blocker :source)))
                                  "当前快捷键"))
                       (fallback (and (stringp etaf-key-region-select)
                                      (not (string-empty-p etaf-key-region-select))
                                      (format "，可按 %s %c"
                                              etaf-key-region-select ch))))
                  (push (list :key (char-to-string ch)
                              :events ev
                              :id reg-id
                              :ref (plist-get reg :ref)
                              :label (format "切换至「%s」" label)
                              :region-label label
                              :source title
                              :kind 'region-direct
                              :shadowed-by owner
                              :conflict-note (format "直达键 %c 被「%s」遮蔽%s"
                                                     ch owner (or fallback "")))
                        region-direct-entries)))))))

      ;; 3.4. Viewport-relative 1-9 number reuse in active region or modal scope.
      (when (and etaf-key-number-reuse (null layer3-ref))
        (dolist (item (etaf--keys-collect-number-targets runtime chain boundary-p))
          (let* ((digit (plist-get item :digit))
                 (ev (vector (+ ?0 digit)))
                 (href (plist-get item :ref))
                 (mode (plist-get item :mode)))
            (when (bind-key ev (etaf--keys-command runtime 'number-item href mode))
              (push (list :key (number-to-string digit)
                          :events ev
                          :digit digit
                          :ref href
                          :label (plist-get item :label)
                          :mode mode
                          :source title
                          :kind 'number)
                    number-entries)))))

      ;; 4. Activation (`RET' always; `SPC' only for unbound toggle roles).
      (dolist (ev '([13] [return]))
        (bind-key ev #'etaf-activate))
      (when toggle-ref
        (bind-key [32] #'etaf-activate))

      ;; 5. Optional Vim directions under `app-wins' / `strict'.
      (when (and (eq eff-scheme 'vim)
                 (not (eq etaf-key-vim-conflict-policy 'vim-wins)))
        (dolist (pair etaf--keys-vim-direction-events)
          (bind-key (car pair)
                    (etaf--keys-command runtime 'direction nil (cdr pair)))))

      ;; 6. Control direction aliases & Home/End edges
      ;;    (consistent inside and outside modal/local boundaries).
      (when etaf-key-control-directions
        (dolist (pair etaf--keys-control-direction-events)
          (bind-key (car pair)
                    (etaf--keys-command runtime 'direction nil (cdr pair)))))
      (dolist (pair etaf--keys-edge-events)
        (bind-key (car pair)
                  (etaf--keys-command runtime 'edge nil (cdr pair))))

      ;; 7. Extension key layers (strictly outside modal/local boundaries).
      (unless boundary-p
        (dolist (pair (etaf-runtime-key-layers runtime))
          (let* ((lkey (car pair))
                 (layer (cdr pair))
                 (source (or (plist-get layer :label) (symbol-name lkey))))
            (dolist (entry (plist-get layer :entries))
              (let ((ev (car entry))
                    (cmd (nth 1 entry))
                    (label (nth 2 entry)))
                (when (bind-key ev (etaf--keys-command runtime 'layer nil cmd))
                  (when (and (stringp label) (not (string-empty-p label)))
                    (push (list :key (key-description ev)
                                :events ev
                                :label label
                                :source source
                                :kind 'extension)
                          ext-entries))))))))

      ;; 7.5. Built-in quick-jump, caret, palette and item-actions helpers
      ;;      (fallback below app & extension layers).
      (when (and (stringp etaf-key-quick-jump)
                 (not (string-empty-p etaf-key-quick-jump)))
        (bind-key (etaf--keys-event etaf-key-quick-jump) #'etaf-quick-jump))
      (when (and (stringp etaf-key-caret-toggle)
                 (not (string-empty-p etaf-key-caret-toggle)))
        (bind-key (etaf--keys-event etaf-key-caret-toggle) #'etaf-caret-toggle))
      (when (and (not boundary-p)
                 (stringp etaf-key-palette-open)
                 (not (string-empty-p etaf-key-palette-open)))
        (bind-key (etaf--keys-event etaf-key-palette-open) #'etaf-palette))
      (when (and (null layer3-ref)
                 (stringp etaf-key-item-actions-open)
                 (not (string-empty-p etaf-key-item-actions-open)))
        (bind-key (etaf--keys-event etaf-key-item-actions-open)
                  #'etaf-item-actions-open-current))

      ;; 8. Help-open local-map guard (block captured local chords inside help).
      (when (and boundary-p
                 (buffer-live-p buffer)
                 (buffer-local-value 'etaf--help-state buffer))
        (let ((hdata (plist-get (buffer-local-value 'etaf--help-state buffer) :data)))
          (dolist (group (plist-get hdata :groups))
            (dolist (entry (plist-get group :entries))
              (when-let* ((ev (plist-get entry :events)))
                (bind-key ev #'ignore))))))

      ;; 9. Pointer/wheel bindings resolve at the Host under the pointer.
      (dolist (ev (etaf--keys-collect-pointer-events runtime))
        (unless (etaf--keys-conflicts-in-set-p ev bound)
          (push ev bound)
          (define-key map ev
                      (list 'menu-item "" nil
                            :filter (let ((e ev))
                                      (lambda (_b)
                                        (etaf--keys-pointer-resolve runtime e)))))))

      ;; 10. Outside modal/local boundaries, if sibling or descendant Hosts
      ;;     outside CHAIN declare `:keys' (split panes, card galleries),
      ;;     dispatch pane-scoped events dynamically when point moves off focus.
      (when (not boundary-p)
        (let ((subhost-events (etaf--keys-collect-subhost-events runtime chain)))
          (when subhost-events
            (let ((dynamic-events (copy-sequence subhost-events)))
              (dolist (ref (butlast chain))
                (dolist (binding (plist-get (etaf--keys-props runtime ref) :keys))
                  (when-let* ((eff (etaf--keys-resolve-entry-key runtime binding)))
                    (let ((ev (etaf--keys-event eff)))
                      (unless (or (etaf--keys-pointer-event-p ev)
                                  (member ev dynamic-events))
                        (push ev dynamic-events))))))
              (dolist (ev dynamic-events)
                (let* ((existing (lookup-key map ev t))
                       (static-cmd (and existing (not (numberp existing))
                                        (not (keymapp existing)) existing))
                       (conflict-prefix
                        (cl-some (lambda (b)
                                   (or (etaf--keys-prefix-p b ev)
                                       (etaf--keys-prefix-p ev b)))
                                 bound)))
                  (unless conflict-prefix
                    (define-key map ev
                                (list 'menu-item "" nil
                                      :filter (let ((e ev) (sc static-cmd))
                                                (lambda (_b)
                                                  (etaf--keys-point-resolve
                                                   runtime e sc))))))))))))

      ;; 11. Parent map: O(1) boundary isolation OR canvas defaults below local map.
      (set-keymap-parent map (if boundary-p
                                 etaf--keys-boundary-guard-map
                               etaf--keys-canvas-fallback-map)))

    (cons map
          (list :title title
                :chain chain
                :boundary-p boundary-p
                :scheme eff-scheme
                :vim-conflicts (nreverse vim-conflicts)
                :app-entries (nreverse app-entries)
                :region-direct-entries (nreverse region-direct-entries)
                :number-entries (nreverse number-entries)
                :layer3-entries (nreverse layer3-entries)
                :ext-entries (nreverse ext-entries)
                :framework-entries (etaf--keys-framework-table-entries runtime eff-scheme)
                :bound bound))))

(defun etaf--keys-signature (runtime)
  "Return a lightweight cache signature for RUNTIME's current key state."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (live (and (buffer-live-p buffer) (ebox-buffer-mount buffer)))
         (focus (and live (ebox-focused-node buffer)))
         (scope (and live (ebox-focus-scope buffer)))
         (chain (and live (etaf--keys-chain runtime)))
         (entry-ref (car chain))
         (boundary-p (and chain (etaf--keys-boundary-p runtime (car (last chain)))))
         (pressed-ref (and live (etaf--keys-activation-ref runtime chain)))
         (toggle-ref (and live (etaf--keys-toggle-activation-ref runtime chain)))
         (layer3-ref (and live (etaf--keys-active-layer3-target runtime)))
         (has-numbers (> (hash-table-count (etaf-runtime-number-hosts runtime)) 0))
         (num-refs (and live has-numbers
                        (eq (etaf-runtime-key-state runtime) 'navigation)
                        (null layer3-ref) etaf-key-number-reuse
                        (mapcar (lambda (it) (plist-get it :ref))
                                (etaf--keys-collect-number-targets
                                 runtime chain boundary-p))))
         (help-p (and (buffer-live-p buffer)
                      (and (buffer-local-value 'etaf--help-state buffer) t))))
    (list (etaf-runtime-key-state runtime)
          (and has-numbers (etaf-runtime-rev runtime))
          (etaf-runtime-key-ext-rev runtime)
          (etaf-runtime-cue-rev runtime)
          focus scope entry-ref pressed-ref toggle-ref help-p layer3-ref num-refs
          etaf-direction-scheme
          etaf-key-vim-conflict-policy
          etaf-key-direction-scheme-overrides
          etaf-key-control-directions
          etaf-key-region-select
          etaf-key-help-open
          etaf-key-boundary-policy
          etaf-key-region-direct
          etaf-key-number-reuse
          etaf-key-cue-mode
          etaf-key-quick-jump
          etaf-key-caret-toggle
          etaf-key-palette-open
          etaf-key-item-actions-open
          etaf-key-standard-actions
          etaf-key-app-overrides)))

(defun etaf--keys-sync (runtime &optional force)
  "Compile (when dirty or FORCE) and install RUNTIME's single keymap slot."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((buffer (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buffer)
        (let ((sig (etaf--keys-signature runtime)))
          (when (or force (not (equal sig (etaf-runtime-key-cache-sig runtime))))
            (setf (etaf-runtime-key-cache-sig runtime) sig)
            (let ((active-map
                   (pcase (etaf-runtime-key-state runtime)
                     ('editing
                      (etaf-runtime-key-session-map runtime))
                     ('passthrough
                      (let ((raw (etaf-runtime-key-session-map runtime))
                            (layers (etaf--keys-compile-layers-map runtime)))
                        (if raw
                            (make-composed-keymap (list raw) layers)
                          layers)))
                     (_
                      (let ((compiled (etaf--keys-compile-navigation runtime)))
                        (setf (etaf-runtime-key-table runtime) (cdr compiled))
                        (car compiled))))))
              (setf (etaf-runtime-keymap runtime) active-map)
              (with-current-buffer buffer
                (setq etaf--keys-alist (when active-map (list (cons t active-map)))))
              (etaf--keys-publish-cues runtime))))))))

(defun etaf--keys-sync-all ()
  "Recompile keyboard maps across all mounted Runtimes."
  (when (boundp 'etaf--runtimes)
    (maphash (lambda (_ runtime)
               (when (etaf-runtime-mounted-p runtime)
                 (etaf--keys-sync runtime t)))
             etaf--runtimes)))

(defun etaf--keys-ensure-ascii-input (runtime)
  "Switch back to ASCII input when RUNTIME enters `navigation' state.
Guards against misfiring when RUNTIME is in `passthrough' (e.g. terminal)
or any non-navigation state, when its buffer is not in the selected window,
when a minibuffer is active, or when focus resides in a child frame."
  (when (and runtime
             (etaf-runtime-mounted-p runtime)
             (eq (etaf-runtime-key-state runtime) 'navigation))
    (when etaf-key-auto-ascii-on-navigation
      (let ((buf (etaf-runtime-buffer runtime)))
        (when (buffer-live-p buf)
          (with-current-buffer buf
            (when current-input-method
              (condition-case nil
                  (deactivate-input-method)
                (error nil))))
          (when (and (not noninteractive)
                     (eq (window-buffer (selected-window)) buf)
                     (not (minibufferp (current-buffer)))
                     (not (frame-parent (selected-frame))))
            (cond
             ((fboundp 'sis-set-english)
              (condition-case nil
                  (funcall 'sis-set-english)
                (error nil)))
             ((fboundp 'mac-select-input-source)
              (condition-case nil
                  (funcall 'mac-select-input-source "com.apple.keylayout.ABC")
                (error nil))))))))
    (run-hook-with-args 'etaf-key-navigation-enter-hook runtime)))

(defun etaf--keys-set-state (runtime state &optional session-map)
  "Transition RUNTIME's single keyboard slot to STATE with optional SESSION-MAP."
  (when (and runtime (etaf-runtime-mounted-p runtime))
    (let ((prev (etaf-runtime-key-state runtime)))
      (unless (eq state 'navigation)
        (setf (etaf-runtime-item-action-target runtime) nil
              (etaf-runtime-item-action-return runtime) nil)
        (when (fboundp 'etaf--keys-clear-cue-peek)
          (etaf--keys-clear-cue-peek runtime)))
      (setf (etaf-runtime-key-state runtime) state
            (etaf-runtime-key-session-map runtime) session-map
            (etaf-runtime-key-cache-sig runtime) nil)
      (etaf--keys-sync runtime t)
      (when (and (eq state 'navigation) (not (eq prev 'navigation)))
        (etaf--keys-ensure-ascii-input runtime)))))

(defun etaf--keys-pre-command ()
  "Dismiss any active `hold' region-peek overlay when another command runs."
  (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (when-let* ((peek (and (etaf-runtime-mounted-p runtime)
                           (etaf-runtime-cue-peek-region runtime))))
      (let ((cmd-reg (and (symbolp this-command)
                          (get this-command 'etaf--region-direct-id))))
        (unless (eq cmd-reg peek)
          (when (fboundp 'etaf--keys-clear-cue-peek)
            (etaf--keys-clear-cue-peek runtime)))))))

(defun etaf--keys-post-command ()
  "Keep the current Runtime buffer's compiled keymap synchronized after commands."
  (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (when (etaf-runtime-mounted-p runtime)
      (etaf--keys-sync runtime))))

(defun etaf--keys-after-flush (&optional buffer)
  "Refresh viewport-relative 1-9 targets after Ebox flushes or scrolls.
Triggers a subtle transition flash when scrolling rebinds which visible items
occupy digits 1..9 inside the same active region."
  (let ((buf (or buffer (current-buffer))))
    (when (and (buffer-live-p buf)
               (not etaf--render-phase-p)
               (not etaf--draining)
               (not etaf--keys-in-scroll-hook))
      (let ((etaf--keys-in-scroll-hook t))
        (when-let* ((runtime (etaf-runtime-for-buffer buf)))
          (when (etaf-runtime-mounted-p runtime)
            (let* ((prev-table (etaf-runtime-key-table runtime))
                   (prev-reg (etaf-runtime-cue-active-region runtime))
                   (prev-nums (and prev-table
                                   (mapcar (lambda (it) (plist-get it :ref))
                                           (plist-get prev-table :number-entries)))))
              (etaf--keys-sync runtime)
              (when (and (etaf-runtime-cue-ref-watched runtime)
                         (eq (etaf-runtime-key-state runtime) 'navigation)
                         (null (etaf--keys-active-layer3-target runtime)))
                (let* ((new-table (etaf-runtime-key-table runtime))
                       (new-nums (and new-table
                                      (mapcar (lambda (it) (plist-get it :ref))
                                              (plist-get new-table :number-entries))))
                       (cur-reg (let ((regs (etaf--regions-in-scope runtime)))
                                  (when-let* ((r (etaf--regions-current runtime regs)))
                                    (plist-get r :id)))))
                  (when (and prev-nums new-nums
                             (eq prev-reg cur-reg)
                             (not (equal prev-nums new-nums))
                             (not (eq etaf-key-cue-mode 'hold)))
                    (etaf--keys-trigger-cue-flash runtime 'scroll)))))))))))

(defun etaf--keys-window-scroll (win _start)
  "Synchronize viewport-relative 1-9 cues after Emacs window WIN scrolls."
  (when (and (window-live-p win) (not etaf--keys-in-scroll-hook))
    (let ((buf (window-buffer win)))
      (when (buffer-live-p buf)
        (when-let* ((runtime (etaf-runtime-for-buffer buf)))
          (when (and (etaf-runtime-mounted-p runtime)
                     (> (hash-table-count (etaf-runtime-number-hosts runtime)) 0))
            (etaf--keys-after-flush buf)))))))

;;;; Install / Uninstall / Focus observers

(defun etaf--keys-install (runtime)
  "Install RUNTIME's single keyboard emulation slot and hooks in its buffer."
  (with-current-buffer (etaf-runtime-buffer runtime)
    (add-hook 'ebox-focus-change-functions #'etaf--keys-focus-change nil t)
    (add-hook 'ebox-after-flush-functions #'etaf--keys-after-flush nil t)
    (add-hook 'window-scroll-functions #'etaf--keys-window-scroll nil t)
    (add-hook 'pre-command-hook #'etaf--keys-pre-command nil t)
    (add-hook 'post-command-hook #'etaf--keys-post-command nil t)
    (etaf--regions-install runtime)
    (setq etaf--keys-alist nil)
    (setq-local emulation-mode-map-alists
                (cons 'etaf--keys-alist
                      (remq 'etaf--keys-alist emulation-mode-map-alists))))
  (etaf--keys-sync runtime t))

(defun etaf--keys-uninstall (runtime)
  "Remove RUNTIME's keyboard slot and hooks from its buffer."
  (unwind-protect
      (progn
        (when (fboundp 'etaf--jump-cleanup)
          (etaf--jump-cleanup runtime))
        (when (fboundp 'etaf--keys-delete-cue-overlays)
          (etaf--keys-delete-cue-overlays runtime))
        (if (fboundp 'etaf--keys-cancel-flash-timer)
            (etaf--keys-cancel-flash-timer runtime)
          (when-let* ((timer (etaf-runtime-cue-flash-timer runtime)))
            (when (timerp timer)
              (cancel-timer timer))
            (setf (etaf-runtime-cue-flash-timer runtime) nil))))
    (setf (etaf-runtime-keymap runtime) nil
          (etaf-runtime-key-table runtime) nil
          (etaf-runtime-key-cache-sig runtime) nil
          (etaf-runtime-cue-flash-until runtime) nil
          (etaf-runtime-cue-selecting-region-p runtime) nil
          (etaf-runtime-cue-peek-region runtime) nil
          (etaf-runtime-cue-peek-seq runtime) 0
          (etaf-runtime-cue-overlay-spec runtime) nil
          (etaf-runtime-item-action-target runtime) nil
          (etaf-runtime-item-action-return runtime) nil)
    (let ((buffer (etaf-runtime-buffer runtime)))
      (when (buffer-live-p buffer)
        (with-current-buffer buffer
          (remove-hook 'ebox-focus-change-functions #'etaf--keys-focus-change t)
          (remove-hook 'ebox-after-flush-functions #'etaf--keys-after-flush t)
          (remove-hook 'window-scroll-functions #'etaf--keys-window-scroll t)
          (remove-hook 'pre-command-hook #'etaf--keys-pre-command t)
          (remove-hook 'post-command-hook #'etaf--keys-post-command t)
          (etaf--regions-uninstall runtime)
          (kill-local-variable 'etaf--keys-alist)
          (kill-local-variable 'etaf--help-state))))))

(defun etaf--keys-focus-change (previous node)
  "Notify Hosts left and entered moving PREVIOUS to NODE and recompile keys."
  (when-let* ((runtime (etaf-runtime-for-buffer (current-buffer))))
    (let* ((old (and previous (etaf-runtime-node-host-ref runtime previous)))
           (ref (and node (etaf-runtime-node-host-ref runtime node)))
           (left (and old (cons old (etaf-runtime-host-ancestor-refs runtime old))))
           (entered (and ref (cons ref (etaf-runtime-host-ancestor-refs runtime ref))))
           (nodes (etaf-runtime-nodes runtime))
           (old-seg (and previous (gethash previous nodes)))
           (new-seg (and node (gethash node nodes)))
           (old-id (and old-seg (eq (etaf--seg-kind old-seg) 'host)
                        (etaf--host-id (etaf--seg-data old-seg))))
           (new-id (and new-seg (eq (etaf--seg-kind new-seg) 'host)
                        (etaf--host-id (etaf--seg-data new-seg)))))
      ;; Moving focus away from an open Layer 3 item closes its action strip.
      (when-let* ((l3 (etaf-runtime-item-action-target runtime)))
        (unless (and ref (etaf--regions-contains-p runtime l3 ref))
          (setf (etaf-runtime-item-action-target runtime) nil
                (etaf-runtime-item-action-return runtime) nil)))
      (etaf-batch
        (dolist (phase (list (list 'focus-leave :on-focus-leave left entered)
                             (list 'focus-enter :on-focus-enter entered left)))
          (dolist (each (nth 2 phase))
            (when (and (etaf-runtime-mounted-p runtime)
                       (eq node (ebox-focused-node (etaf-runtime-buffer runtime)))
                       (not (member each (nth 3 phase))))
              (let ((props (etaf--keys-props runtime each)))
                (when (and (functionp (plist-get props (nth 1 phase)))
                           (not (plist-get props :disabled)))
                  (etaf-dispatch-event runtime each (car phase))))))))
      (when (etaf-runtime-mounted-p runtime)
        (let* ((regions (etaf--regions-in-scope runtime))
               (new-reg (etaf--regions-current runtime regions))
               (new-reg-id (and new-reg (plist-get new-reg :id)))
               (prev-reg-id (etaf-runtime-cue-active-region runtime)))
          (setf (etaf-runtime-cue-active-region runtime) new-reg-id)
          (etaf--keys-sync runtime)
          (when (and prev-reg-id new-reg-id (not (eq prev-reg-id new-reg-id))
                     (not (eq etaf-key-cue-mode 'hold)))
            (etaf--keys-trigger-cue-flash runtime 'focus-region-switch)))
        (unless (eql old-id new-id)
          (when (and etaf-key-focus-echo (not noninteractive) entered
                     (not (current-message)))
            (when-let* ((help (cl-some
                               (lambda (r)
                                 (let ((h (plist-get (etaf--keys-props runtime r) :help-echo)))
                                   (and (stringp h) (not (string-empty-p h)) h)))
                               entered)))
              (let ((message-log-max nil))
                (message "%s" help))))
          (etaf--run-runtime-hooks 'etaf-runtime-focus-change-functions
                                   runtime old-id new-id))))))

;;;; Transient keymaps

(defun etaf--transient-begin (bindings keep-pred on-exit on-cancel prompt)
  "Internal implementation of `etaf-transient-begin'."
  (let ((map (make-sparse-keymap))
        (exited nil)
        (raw-exit nil)
        (has-escape nil))
    (cl-labels
        ((finish ()
           (unless exited
             (setq exited t)
             (when (functionp raw-exit)
               (let ((fn raw-exit))
                 (setq raw-exit nil)
                 (funcall fn)))
             (when (functionp on-exit)
               (funcall on-exit)))))
      (cond
       ((keymapp bindings)
        (map-keymap
         (lambda (ev binding)
           (when (or (equal ev ?\C-g) (equal (vector ev) [?\C-g]))
             (signal 'etaf-runtime-error
                     (list "Transient keymap cannot bind native C-g")))
           (when (or (eq ev 'escape) (equal (vector ev) [escape]))
             (setq has-escape t))
           (define-key map (vector ev) binding))
         bindings))
       ((proper-list-p bindings)
        (dolist (entry bindings)
          (let* ((raw-key (car entry))
                 (cmd (if (consp (cdr entry)) (cadr entry) (cdr entry)))
                 (ev (etaf--keys-event raw-key)))
            (when (and (> (length ev) 0)
                       (equal (vector (aref ev 0)) [?\C-g]))
              (signal 'etaf-runtime-error
                      (list "Transient keymap cannot bind native C-g")))
            (when (equal ev [escape])
              (setq has-escape t))
            (define-key map ev cmd))))
       (t
        (signal 'etaf-runtime-error
                (list "Transient bindings must be a keymap or list" bindings))))
      (unless has-escape
        (define-key map [escape]
                    (lambda ()
                      (interactive)
                      (finish)
                      (when (functionp on-cancel)
                        (funcall on-cancel)))))
      (when (stringp prompt)
        (message "%s" prompt))
      (setq raw-exit
            (set-transient-map
             map
             (when keep-pred
               (lambda () (and (not exited) (funcall keep-pred))))
             #'finish))
      #'finish)))

;;;###autoload
(cl-defun etaf-transient-begin (bindings &key keep-pred on-exit on-cancel prompt)
  "Install a transient keymap obeying ETAF keyboard invariants.
BINDINGS is a sparse keymap or an alist/list of `(KEY COMMAND)' pairs.
Signals `etaf-runtime-error' if BINDINGS attempts to bind native `C-g'.
Escape cancels through ON-CANCEL unless BINDINGS binds `[escape]' itself.
KEEP-PRED is passed to `set-transient-map'; ON-EXIT runs at most once when
the transient interaction finishes.  PROMPT, when a string, is shown via
`message'.  Return a zero-argument exit function."
  (etaf--transient-begin bindings keep-pred on-exit on-cancel prompt))

;;;; Extension key layers & Runtime dismiss handler

;;;###autoload
(defun etaf-runtime-set-key-layer (runtime key entries &optional label priority)
  "Register or replace extension key layer KEY on mounted RUNTIME.
KEY is a non-nil symbol.  ENTRIES is a list of `(KEY-DESC COMMAND [LABEL])'
items; nil removes KEY.  Framework-reserved first events signal
`etaf-runtime-error'.  LABEL names the source in keyboard help, and PRIORITY
is an integer (default 50, lower wins).  Return the active key descriptions."
  (etaf--assert-not-rendering 'set-key-layer)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (symbolp key) key)
    (signal 'etaf-runtime-error (list "Key layer key must be a non-nil symbol" key)))
  (unless (proper-list-p entries)
    (signal 'etaf-runtime-error (list "Key layer entries must be a list" entries)))
  (when (and label (not (stringp label)))
    (signal 'etaf-runtime-error (list "Key layer label must be a string or nil" label)))
  (let ((prio (or priority 50))
        (reserved (etaf--keys-reserved-events)))
    (unless (integerp prio)
      (signal 'etaf-runtime-error (list "Key layer priority must be an integer" prio)))
    (if (null entries)
        (progn
          (setf (etaf-runtime-key-layers runtime)
                (assq-delete-all key (etaf-runtime-key-layers runtime)))
          (cl-incf (etaf-runtime-key-ext-rev runtime))
          (etaf--keys-sync runtime)
          nil)
      (let ((validated nil)
            (normalized nil)
            (active nil))
        (dolist (item entries)
          (unless (and (proper-list-p item) (>= (length item) 2) (<= (length item) 3))
            (signal 'etaf-runtime-error (list "Invalid key layer entry" item)))
          (let* ((raw-key (nth 0 item))
                 (cmd (nth 1 item))
                 (desc (nth 2 item)))
            (unless (or (stringp raw-key) (vectorp raw-key))
              (signal 'etaf-runtime-error (list "Invalid key layer sequence" raw-key)))
            (unless (or (functionp cmd) (commandp cmd))
              (signal 'etaf-runtime-error (list "Invalid key layer command" cmd)))
            (when (and desc (not (stringp desc)))
              (signal 'etaf-runtime-error (list "Invalid key layer label" desc)))
            (let* ((event (etaf--keys-event raw-key))
                   (first-ev (and (> (length event) 0) (vector (aref event 0)))))
              (when (or (= (length event) 0)
                        (member first-ev reserved))
                (signal 'etaf-runtime-error
                        (list "Extension key layer cannot bind reserved key"
                              (key-description event))))
              (push (list event cmd desc) validated))))
        (let* ((others (assq-delete-all key (etaf-runtime-key-layers runtime)))
               (claimed (cl-loop for (_k . l) in others
                                 append (mapcar #'car (plist-get l :entries)))))
          ;; Also avoid prefix conflicts with active Host keys in current chain.
          (dolist (item (etaf--keys-entries runtime (etaf--keys-chain runtime)))
            (when-let* ((eff (etaf--keys-resolve-entry-key runtime (cdr item))))
              (push (etaf--keys-event eff) claimed)))
          (dolist (item (nreverse validated))
            (let ((event (nth 0 item))
                  (cmd (nth 1 item))
                  (desc (nth 2 item)))
              (unless (cl-some (lambda (other)
                                 (or (etaf--keys-prefix-p other event)
                                     (etaf--keys-prefix-p event other)))
                               claimed)
                (push event claimed)
                (push (list event cmd desc) normalized)
                (push (key-description event) active))))
          (let* ((entry (cons key (list :priority prio
                                        :label label
                                        :entries (nreverse normalized))))
                 (merged (sort (cons entry others)
                               (lambda (a b)
                                 (< (plist-get (cdr a) :priority)
                                    (plist-get (cdr b) :priority))))))
            (setf (etaf-runtime-key-layers runtime) merged)
            (cl-incf (etaf-runtime-key-ext-rev runtime))
            (etaf--keys-sync runtime)))
        (nreverse active)))))

;;;###autoload
(defun etaf-runtime-set-dismiss-handler (runtime handler)
  "Set RUNTIME's fallback Escape dismiss HANDLER (a zero-arg function or nil).
Host `:on-dismiss' callbacks and local/modal scope boundaries still take
precedence; native `C-g' is never bound."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (or (null handler) (functionp handler))
    (signal 'etaf-runtime-error
            (list "Dismiss handler must be a function or nil" handler)))
  (setf (etaf-runtime-dismiss-handler runtime) handler)
  (cl-incf (etaf-runtime-key-ext-rev runtime))
  (etaf--keys-sync runtime))

;;;###autoload
(defun etaf-runtime-clear-key-layer (runtime &optional key)
  "Remove extension key layer KEY (or all when nil) from mounted RUNTIME.
Return the number of layers removed."
  (etaf--assert-not-rendering 'clear-key-layer)
  (setq runtime (etaf-runtime-require-mounted runtime))
  (when (and key (not (symbolp key)))
    (signal 'etaf-runtime-error (list "Key layer key must be a symbol or nil" key)))
  (let ((layers (etaf-runtime-key-layers runtime)))
    (if (null key)
        (let ((n (length layers)))
          (setf (etaf-runtime-key-layers runtime) nil)
          (when (> n 0)
            (cl-incf (etaf-runtime-key-ext-rev runtime))
            (etaf--keys-sync runtime))
          n)
      (if (assq key layers)
          (progn
            (setf (etaf-runtime-key-layers runtime)
                  (assq-delete-all key layers))
            (cl-incf (etaf-runtime-key-ext-rev runtime))
            (etaf--keys-sync runtime)
            1)
        0))))

;;;; Keyboard drag & move/resize bindings

;;;###autoload
(defun etaf-drag-step (runtime host-ref columns rows)
  "Drag HOST-REF in mounted RUNTIME by COLUMNS and ROWS from the keyboard."
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (and (numberp columns) (numberp rows))
    (signal 'etaf-event-error (list "Drag step COLUMNS and ROWS must be numbers")))
  (let* ((buffer (etaf-runtime-buffer runtime))
         (node (or (etaf-runtime-host-node runtime host-ref)
                   (signal 'etaf-event-error
                           (list "No committed Host reference" host-ref))))
         (window (or (get-buffer-window buffer) (selected-window)))
         (metrics (etaf-display-metrics runtime))
         (delta (cons (* columns (plist-get metrics :char-width))
                      (* rows (plist-get metrics :line-height))))
         (base (list :event last-input-event :node node :window window
                     :buffer buffer :start (cons 0 0) :reason nil :keyboard t)))
    (etaf-dispatch-event runtime host-ref 'drag
                         (append (list :phase 'start :position (cons 0 0)
                                       :delta (cons 0 0))
                                 base)
                         t)
    (etaf-dispatch-event runtime host-ref 'drag
                         (append (list :phase 'end :position delta :delta delta)
                                 base)
                         t)
    host-ref))

(defun etaf--keys-current-step (columns rows)
  "Drag the Host whose `:keys' entry is running by COLUMNS and ROWS."
  (let ((runtime (plist-get etaf--current-event :runtime))
        (ref (plist-get etaf--current-event :host-ref)))
    (unless (and runtime ref)
      (signal 'etaf-event-error (list "Keyboard drag requires a Host key event")))
    (etaf-drag-step runtime ref columns rows)))

(defun etaf--keys-move-bindings (axis)
  "Return the `:keys' moving a draggable Host along AXIS with M-arrows."
  (let (keys)
    (when (memq axis '(nil x both))
      (push (list "M-<left>" (lambda () (etaf--keys-current-step -1 0)) "Move left") keys)
      (push (list "M-<right>" (lambda () (etaf--keys-current-step 1 0)) "Move right") keys))
    (when (memq axis '(nil y both))
      (push (list "M-<up>" (lambda () (etaf--keys-current-step 0 -1)) "Move up") keys)
      (push (list "M-<down>" (lambda () (etaf--keys-current-step 0 1)) "Move down") keys))
    (nreverse keys)))

(defun etaf--keys-resize-bindings (edges)
  "Return the `:keys' resizing a Host with EDGES by M-S-arrows."
  (let ((dx (cond ((memq 'right edges) 1) ((memq 'left edges) -1)))
        (dy (cond ((memq 'bottom edges) 1) ((memq 'top edges) -1)))
        keys)
    (when dx
      (push (list "M-S-<right>" (lambda () (etaf--keys-current-step dx 0)) "Wider") keys)
      (push (list "M-S-<left>" (lambda () (etaf--keys-current-step (- dx) 0)) "Narrower")
            keys))
    (when dy
      (push (list "M-S-<down>" (lambda () (etaf--keys-current-step 0 dy)) "Taller") keys)
      (push (list "M-S-<up>" (lambda () (etaf--keys-current-step 0 (- dy))) "Shorter")
            keys))
    (nreverse keys)))

;;;; Region and direction navigation

(defun etaf--direction-handler (runtime ref direction)
  "Run the nearest enabled `:on-direction' from REF in RUNTIME's key scope."
  (cl-loop for candidate in (etaf--keys-chain runtime ref)
           for props = (etaf--keys-props runtime candidate)
           for handler = (plist-get props :on-direction)
           when (and (functionp handler) (not (plist-get props :disabled)))
           return (let ((result (funcall handler direction)))
                    (unless (memq result '(handled hold release))
                      (signal 'etaf-event-error
                              (list (format ":on-direction returned %S; expected handled, hold or release"
                                            result))))
                    result)))

(defun etaf--direction-step (runtime ref direction)
  "Step a focused separator or slider REF in DIRECTION; return REF or nil."
  (when ref
    (let* ((event (car (rassoc direction etaf--keys-direction-events)))
           (step (and event (cdr (assoc event etaf--keys-step-events)))))
      (when (and step (eq (etaf--keys-step-ref runtime event) ref))
        (etaf-drag-step runtime ref (car step) (cdr step))
        ref))))

(defun etaf--direction-move (runtime ref direction)
  "Move focus from REF in DIRECTION, respecting `etaf-key-boundary-policy'."
  (let* ((buffer (etaf-runtime-buffer runtime))
         (regions (etaf--regions-in-scope runtime ref))
         (region (etaf--regions-containing runtime regions ref))
         (root (and region (etaf-runtime-host-node runtime (plist-get region :ref)))))
    (if region
        (if-let* ((node (and root (ebox-focus-direction direction buffer root))))
            (etaf-runtime-node-host-ref runtime node)
          (unless (eq etaf-key-boundary-policy 'hold)
            (when-let* ((target (etaf--regions-neighbor runtime regions direction)))
              (etaf--regions-focus runtime
                                   (cl-find target regions
                                            :key (lambda (item) (plist-get item :id)))))))
      (if-let* ((node (ebox-focus-direction direction buffer
                                              (etaf--keys-scope-root runtime ref))))
          (etaf-runtime-node-host-ref runtime node)
        (pcase direction
          ('down (ebox-scroll-down 1))
          ('up (ebox-scroll-up 1)))
        nil))))

;;;###autoload
(defun etaf-direction (direction &optional runtime)
  "Move DIRECTION in mounted RUNTIME and return the focused Host reference.
DIRECTION is `up', `down', `left' or `right'.  Order: nearest `:on-direction'
handler (`handled'/`hold'/`release'); focused separator or slider step; focus
movement inside the surrounding region, crossing into the adjacent region at
its edge unless `etaf-key-boundary-policy' is `hold'."
  (interactive
   (list (intern (completing-read "Direction: " '("up" "down" "left" "right")
                                  nil t nil nil "down"))))
  (setq runtime (etaf-runtime-require-mounted runtime))
  (unless (memq direction '(up down left right))
    (signal 'etaf-event-error (list (format "Unknown direction %S" direction))))
  (with-current-buffer (etaf-runtime-buffer runtime)
    (let ((ref (car (etaf--keys-chain runtime (etaf-focused-host-ref runtime)))))
      (if (memq (etaf--direction-handler runtime ref direction) '(handled hold))
          (etaf-focused-host-ref runtime)
        (or (etaf--direction-step runtime ref direction)
            (etaf--direction-move runtime ref direction))))))

;;;###autoload
(defun etaf-set-direction-scheme (scheme &optional runtime)
  "Select the direction SCHEME (`arrows' or `vim') and recompile keymaps.
Under `strict' `etaf-key-vim-conflict-policy', signals `user-error' when a
mounted Runtime conflicts with `h/j/k/l'; under `app-wins' (default),
`fallback-arrows' or `vim-wins', switches cleanly without breaking apps.
Return SCHEME."
  (interactive
   (list (intern (completing-read "Direction scheme: " '("arrows" "vim")
                                  nil t nil nil (symbol-name etaf-direction-scheme)))))
  (unless (memq scheme '(arrows vim))
    (signal 'etaf-event-error (list (format "Unknown direction scheme %S" scheme))))
  (when (and (eq scheme 'vim)
             (eq etaf-key-vim-conflict-policy 'strict))
    (let (conflicts)
      (dolist (item (if runtime
                        (list (etaf-runtime-require-mounted runtime))
                      (let (runtimes)
                        (maphash (lambda (_ item)
                                   (when (etaf-runtime-mounted-p item)
                                     (push item runtimes)))
                                 etaf--runtimes)
                        runtimes)))
        (setq conflicts
              (append conflicts
                      (mapcar (lambda (c) (plist-get c :reason))
                              (etaf--direction-vim-conflicts item)))))
      (when conflicts
        (user-error "Vim direction scheme conflicts: %s"
                    (string-join conflicts "; ")))))
  (setq etaf-direction-scheme scheme)
  (etaf--keys-sync-all)
  scheme)

(provide 'etaf-keys)

;;; etaf-keys.el ends here
