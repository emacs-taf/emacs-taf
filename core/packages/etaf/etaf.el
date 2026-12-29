;;; etaf.el --- Text application framework facade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.3.32
;; Package-Requires: ((emacs "29.1") (ebox "3.1.25") (ecss "0.1.8"))
;; Keywords: ui, tools, convenience
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; The ETAF framework: a retained view layer that compiles a declarative
;; form into boxes, lays them out, and paints them into an Emacs buffer.
;;
;; `pmset' is optional: on macOS it only annotates latency records with
;; the local power state, and its absence leaves that field unknown.
;;
;; Public API
;;
;; Load this package with (require 'etaf) after adding the repository
;; root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.  The ETAF Reference Manual contains workflows.
;;
;; Function: etaf-activate (&optional runtime)
;;;###autoload (autoload 'etaf-activate "lisp/etaf-events" nil t)
;; Dispatch `press' for the focused Host, or the interaction boundary at point.
;;
;; RUNTIME is the mounted Runtime to activate, or nil for the current buffer.
;; Live keyboard focus wins even when publication or inspection moved point;
;; without focus, position lookup uses committed Ebox node keymaps. Native
;; RET/return activation follows the same rule. Pointer presses keep their
;; clicked target. Enabled press handlers are
;; native activation/navigation targets; disabled or callbackless controls block
;; ancestor activation. Ebox remains the focus and native keymap authority.
;;
;; Function: etaf-appearance ()
;;;###autoload (autoload 'etaf-appearance "etaf" nil nil)
;; Return the appearance inherited from the nearest host, or the frame mode.
;;
;; The value is `light' or `dark'.  A host that renders a surface of a
;; different appearance than its frame (a light panel inside a dark frame)
;; provides it with `etaf-appearance-provide'; a provided ref is read
;; reactively, so the Components below re-render when the host switches.
;;
;; A palette derived from faces reads this inside its own computation, the one
;; a Theme computed or a render holds: Ebox resolves colors while a View
;; renders, so an application that read the faces once at mount keeps the
;; colors of the theme that was active then.  Reading this registers the
;; switch Emacs reports through `enable-theme-functions' and recomputes the
;; palette from the new faces.
;;
;; Function: etaf-appearance-mode (&optional override)
;;;###autoload (autoload 'etaf-appearance-mode "etaf" nil nil)
;; Return a computed appearance mode that follows the host.
;;
;; OVERRIDE, when non-nil, is a ref holding `light' or `dark' and wins; that
;; is what an application's own light/dark switch writes.  The computed tracks
;; the host appearance, so a Component that reads it re-renders when the host
;; switches.
;;
;; Function: etaf-appearance-provide (appearance)
;;;###autoload (autoload 'etaf-appearance-provide "etaf" nil nil)
;; Provide APPEARANCE (`light' or `dark') to the current Component subtree.
;;
;; APPEARANCE may be a ref or a computed, so a host that switches appearance
;; republishes the subtree without re-rendering it.  An invalid value signals
;; `etaf-context-error' before anything is provided.
;;
;; Function: etaf-behavior-context-info (context)
;;;###autoload (autoload 'etaf-behavior-context-info "lisp/etaf-behavior" nil nil)
;; Return CONTEXT's installation facts as a fresh plist.
;; CONTEXT comes from `etaf-current-behavior-context` during an installer.
;; Keys are :runtime (the owning Runtime), :host-ref (the effective Host reference)
;; and :properties (installation-time semantic Host properties).
;; The plist and property container are fresh; contained values retain identity
;; and must be treated as read-only. These facts remain readable after cleanup,
;; but do not certify that the Host is still mounted.
;; Use Runtime public queries for committed state, and return installer cleanup
;; to release resources on replacement, rollback or unmount.
;; Invalid CONTEXT signals `etaf-behavior-error`.
;;
;; Function: etaf-behavior-create (name &rest attributes)
;;;###autoload (autoload 'etaf-behavior-create "lisp/etaf-behavior" nil nil)
;; Create a Behavior spec named NAME from keyword ATTRIBUTES.
;;
;; The reserved `:install' attribute is an optional zero-argument installer that
;; returns nil or a cleanup function; it is not merged into Host properties.
;;
;; Error: etaf-behavior-error
;; Invalid ETAF Behavior
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Macro: etaf-batch (&rest body)
;;;###autoload (autoload 'etaf-batch "etaf" nil nil 'macro)
;; Evaluate BODY in one reactive batch and return its last value, or nil for
;; an empty body. Nested batches join the outermost scope. Use for several
;; related state writes; the function form and failure contract follow below.
;;
;; Function: etaf-call-with-batch (function)
;;;###autoload (autoload 'etaf-call-with-batch "etaf" nil nil)
;; Call zero-argument FUNCTION and return its result after pending reactive
;; work finishes. Ref writes are immediately readable; existing observers and
;; Runtime updates wait for the outermost batch. Events use this
;; same boundary, so explicit batches compose with their callbacks.
;; If FUNCTION errors or quits, pending work still drains before its original
;; condition is re-signaled. Written refs remain changed; the batch provides
;; neither rollback nor atomic publication across Runtimes. If only draining
;; fails, that condition signals. FUNCTION must be callable; use outside
;; rendering on the main Emacs event loop. This scope is synchronous: later
;; asynchronous callbacks must establish their own batch. No resource or
;; Runtime ownership is transferred to the batch.
;;
;; Function: etaf-next-tick (function)
;;;###autoload (autoload 'etaf-next-tick "etaf" nil nil)
;; Call zero-argument FUNCTION after pending reactive work is published and
;; return nil. Inside a batch, event callback or effect, FUNCTION runs once
;; the outermost batch drained and mounted Runtimes wrote their buffers, so
;; Hosts created by earlier writes have positions and scroll ranges; use it
;; to scroll to or focus a row that a callback just added. Outside a batch
;; FUNCTION runs immediately. Queued functions run in order, also after a
;; failed drain; the first error they signal is re-signaled. Not during
;; rendering.
;;
;; Error: etaf-component-call-error
;; Invalid ETAF Component call
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-check-prop (property value valid-p expected &optional component)
;;;###autoload (autoload 'etaf-check-prop "etaf" nil nil)
;; Return VALUE when VALID-P is non-nil; otherwise report an input error.
;; PROPERTY is a keyword and EXPECTED is a description string. COMPONENT names
;; the input owner, defaulting to the Component whose :validate form is running.
;; Helpers outside validation supply COMPONENT explicitly. Checks must not mutate
;; input values or perform external effects. Failure signals etaf-component-call-error
;; naming the component, property, received value and expectation. Large values
;; are abbreviated; no resources are copied or owned.
;; Use (etaf-check-prop :count count (natnump count) "a nonnegative integer")
;; in a Component's ordinary Elisp :validate form. Malformed check metadata
;; signals etaf-component-definition-error.
;;
;; Error: etaf-component-definition-error
;; Invalid ETAF Component definition
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-component-redefine-run (function)
;;;###autoload (autoload 'etaf-component-redefine-run "etaf" nil nil)
;; Run FUNCTION while allowing intentional Component redefinition.
;;
;; Duplicate Component definitions remain errors except for unchanged declarations
;; reloaded from the same library, which keep their original definition. Authoring
;; tools use this boundary after disposing the old Runtime to replace a declaration
;; or refresh its captured values, even when its source text is unchanged.
;;
;; Function: etaf-component-set-styles (name styles)
;;;###autoload (autoload 'etaf-component-set-styles "etaf" nil nil)
;; Replace the static style form for Component NAME with STYLES.
;;
;; STYLES must use the same `((SELECTOR PROPERTY VALUE ...) ...)'
;; contract accepted by `etaf-define-component'.  This small runtime authoring
;; hook is useful to tools which reload a stylesheet without redefining the
;; Component itself, such as a source/preview playground.  The next mount or
;; render observes the replacement; existing mounted runtimes are not flushed
;; implicitly.
;;
;; Function: etaf-computed (getter &key test name)
;;;###autoload (autoload 'etaf-computed "etaf" nil nil)
;; Create a lazy cached value computed by zero-argument GETTER.
;;
;; TEST optionally compares old and new values.  NAME optionally labels the
;; computed value.  Mounted consumers retain their publication when all their
;; reactive inputs compare unchanged.  A computed created during Component
;; setup runs its getter in that Component's environment on every later run,
;; so `etaf-inject', `etaf-current-runtime' and `etaf-viewport' reads inside
;; it keep working after the first run.  Unobserved computations stay lazy.
;;
;; Function: etaf-computed-p (x)
;;;###autoload (autoload 'etaf-computed-p "etaf" nil nil)
;;
;;
;; Error: etaf-context-error
;; Invalid ETAF Context operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-current-behavior-context ()
;;;###autoload (autoload 'etaf-current-behavior-context "lisp/etaf-behavior" nil nil)
;; Return the Behavior context active during an installer, or nil.
;;
;; Function: etaf-current-prop (name)
;;;###autoload (autoload 'etaf-current-prop "etaf" nil nil)
;; Return current Component prop NAME.
;;
;; NAME is normally an ordinary symbol used by the `:setup' lexical shorthand.
;; The function is also useful to code that deliberately avoids that shorthand.
;;
;; Function: etaf-current-slot (name &optional fallback)
;;;###autoload (autoload 'etaf-current-slot "etaf" nil nil)
;; Return composable children for slot NAME, or FALLBACK when absent.
;; Supplied children retain caller Context and style ownership when passed,
;; appended or wrapped as View children. Treat each child value as opaque;
;; use only during Component render and do not retain beyond its Runtime.
;;
;; Function: etaf-current-slots ()
;;;###autoload (autoload 'etaf-current-slots "etaf" nil nil)
;; Return the current Component's slot alist of opaque composable children.
;; Values follow etaf-current-slot ownership and lifecycle constraints.
;;
;; Macro: etaf-define-behavior (name arguments &rest body)
;;;###autoload (autoload 'etaf-define-behavior "lisp/etaf-behavior" nil nil 'macro)
;; Define ordinary Behavior constructor NAME with ARGUMENTS and BODY.
;;
;; The constructor must return `etaf-behavior-create' data.  This is a function
;; definition convenience, not a second runtime or visual node model.
;;
;; Macro: etaf-define-component (name arguments &rest clauses)
;;;###autoload (autoload 'etaf-define-component "etaf" nil nil 'macro)
;; Define Component NAME from prop ARGUMENTS and CLAUSES.
;;
;; Reloading an identical declaration from the same library (source or bytecode)
;; retains its original definition, captured values and mounted instances. This
;; is not hot replacement: changed declarations, other libraries and ordinary
;; evaluated duplicates still signal etaf-component-call-error. To replace a
;; definition or refresh its captured values, dispose its Runtimes and use
;; etaf-component-redefine-run.
;;
;; Choose exactly one authoring frontend:
;;
;;   (etaf-define-component NAME (&key PROPS)
;;     [:bindings ((NAME INITIALIZER) ...)]
;;     [:validate ORDINARY-ELISP]
;;     [:setup SETUP]
;;     :view VIEW
;;     :styles ((SELECTOR ATTR ...)))
;;
;; or:
;;
;;   (etaf-define-component NAME (&key PROPS)
;;     [:bindings ((NAME INITIALIZER) ...)]
;;     [:validate ORDINARY-ELISP]
;;     [:setup SETUP]
;;     :render ORDINARY-ELISP
;;     :styles ((SELECTOR ATTR ...)))
;;
;; `:bindings' initializes named values once, in let* order, before optional
;; `:setup'.  Initializers can use initial props and earlier bindings.  Setup,
;; both View frontends and their callbacks can refer directly to these stable
;; values.  Names must be distinct ordinary symbols, not declared props.
;; Ref/computed/watch/local-ref ownership remains the Component Scope; failed
;; initialization disposes it.  Reorder retains values; replacement/unmount
;; releases the instance.  Rebinding a lexical name with setq does not replace
;; its stored value: mutate refs explicitly through `etaf-value'.
;;
;; With named bindings, optional `:setup' performs initialization; its return
;; value is ignored.  Without bindings, setup can return opaque state read by
;; the advanced `etaf-state' accessor, but not a render function.  `:view'
;; is unquoted DSL; `:render' is ordinary Elisp returning the same typed View,
;; usually through `etaf-view'.  `etaf-node' also constructs Views
;; programmatically.  Both frontends use the same prop and slot rules.  Declared
;; props are lexical snapshots for each setup or render evaluation; callbacks
;; may refer to them directly.  Passed refs retain identity and live value reads.
;; Business prop values use the reactive shallow equality rule: replacing an
;; object updates the retained instance even when its contents compare equal.
;; Keyed list items follow the same rule; keys retain instances, not old inputs.
;; Keep reactive value reads inside the View properties or expressions they
;; update.  A Component that reads a passed source, such as a ref, in its own
;; render re-renders alone when that source changes; its parent and its
;; siblings keep their instances, so a keyed list of block Components repaints
;; the block whose input changed.  Use `etaf-prop' in a binding initializer for
;; a tracked input; a plain prop variable in initialization is an initial
;; snapshot.
;;
;; A fragment result keeps its children in the enclosing Host layout, including
;; projected slots and stateful children. Component retention adds no visual
;; container. Declare a layout Host explicitly when the Component needs one.
;; Output may change between nil, one View and a fragment without resetting the
;; Component's bindings. Keyed children retain state while present; removal
;; releases their own instances even when the parent remains mounted.
;;
;; Props accept NAME or (NAME DEFAULT) after &key.  Defaults evaluate in order
;; on first missing input and can read earlier props.  Explicit nil is supplied.
;; Mounted instances retain successfully published defaults until replacement or
;; unmount; pure rendering evaluates defaults anew.  Default expressions must be
;; safe to retry after rejected publication; allocate mutable values explicitly.
;;
;; Optional :validate runs ordinary Elisp with resolved lexical props after
;; defaults, before bindings/setup or updated inputs are published. Its return
;; is ignored; etaf-check-prop or any signaled error rejects the input. Pure
;; rendering and mounted input evaluation share this phase. Validation must be
;; pure and may run again; it cannot use instance bindings, state, slots or
;; lifecycle. Check reactive handles by type and keep their live value reads and
;; value-dependent checks in rendering. Rejected input preserves the published
;; props and callbacks but does not undo the caller's business ref write.
;;
;; Component rules use ECSS author origin, specificity, source order and
;; importance through Ebox. &/:scope match each topmost owned Host; ordinary
;; selectors match owned descendants. Slots retain caller ownership and fallback
;; retains the consumer's scope. Inline declarations remain separate cascade input.
;;
;; Function: etaf-call-with-input (reader)
;;;###autoload (autoload 'etaf-call-with-input "lisp/etaf-events" nil nil)
;; Run zero-argument native input READER from the current Host event callback.
;; Ebox restores logical focus and checks that the same mounted Host remains
;; visible and enabled; invalidation signals a subtype of quit. Return the
;; reader result without applying application state. Reader errors and user
;; quit propagate. Calls outside events signal etaf-event-error. Native editing
;; owns its minibuffer or separate buffer; it must not edit the rendered surface.
;;
;; Function: etaf-dispatch-event (runtime host-ref kind &optional payload (payload-p nil))
;;;###autoload (autoload 'etaf-dispatch-event "lisp/etaf-events" nil nil)
;; Dispatch KIND for HOST-REF through mounted RUNTIME.
;; Native Hosts support :on-press activation and :on-drag gestures. ON-DRAG
;; receives the gesture plist documented by `ebox-keymap-create' :drag, once
;; per start/move/end/cancel phase. Each phase runs in its own reactive event
;; batch and publishes before the next pointer event. Primary-button tracking
;; belongs to Ebox; when both handlers are supplied, press is keyboard-only.
;; A Host with :drag-edge receives an extra `edge' phase while the pointer
;; rests in or past the window's edge band during the drag, with :edges naming
;; the edges, :overshoot the pointer's distance past the text area and :elapsed
;; the seconds since the previous edge phase; the callback owns any scrolling
;; of its own viewport.
;; Generated pointer gestures publish Ebox :active state through component
;; styles while held; pointer activation clears it before invoking :on-press.
;; Explicit event dispatch and keyboard activation do not create pointer state.
;; :on-swipe receives `left' or `right', the finger direction of one horizontal
;; two-finger trackpad gesture over the Host or its descendants; the nearest
;; enabled Host with :on-swipe handles it and momentum is absorbed (see
;; `ebox-wheel-swipe').  It does not make the Host activatable or change its
;; pointer.  :on-scroll on an `:overflow scroll' Host receives the new line
;; offset after the wheel, scroll keys or an `etaf-scroll-*' call changes it,
;; for example to load older rows when a history reaches offset 0; content
;; growth that keeps a pinned `:scroll-anchor end' Host at its end is not a
;; scroll.
;; Callbacks follow the current committed Host. A retained disabled Host can
;; receive native cancellation; removed or unmounted Hosts receive no more
;; application callbacks. Their Component scopes clean up normally. Other
;; :on-* names require explicit dispatch and do not imply native event support.
;; `:on-press-capture' is the one explicit ancestor hook: after a target press
;; callback succeeds, committed ancestor capture handlers run nearest-first.
;; Ordinary :on-press callbacks never bubble implicitly. `:on-focus-leave'
;; runs on enabled Hosts focus moves out of, then `:on-focus-enter' on those
;; it moves into, nearest first in each phase. Shared ancestors are skipped.
;; Both take no arguments and share one reactive batch; they observe the
;; already accepted focus, whether moved by Tab, arrows, a press or `etaf-focus'.
;; Redirecting focus stops notifications for the superseded destination.
;; These are movement notifications, not teardown hooks; removed/unmounted
;; Hosts use Component lifecycle cleanup instead.
;;
;;   When PAYLOAD-P is non-nil, pass PAYLOAD as the callback's only argument;
;; otherwise call the local callback with no arguments.
;;
;; Function: etaf-drag-step (runtime host-ref columns rows)
;;;###autoload (autoload 'etaf-drag-step "lisp/etaf-keys-workspace" nil nil)
;; Drag HOST-REF in mounted RUNTIME (nil: current) by COLUMNS and ROWS from the
;; keyboard and return HOST-REF.  Dispatch one `start' and one `end' gesture to
;; its :on-drag with a pixel delta of COLUMNS character widths and ROWS line
;; heights, so every pointer drag handler, including the draggable and
;; resizable Behaviors, also works from keys.  The gestures carry `:keyboard'
;; t.  Non-numeric steps or a missing Host signal etaf-event-error.
;;
;; Function: etaf-event-target-within-p (host-ref)
;;;###autoload (autoload 'etaf-event-target-within-p "lisp/etaf-events" nil nil)
;; Return non-nil when the current event's target is HOST-REF or inside it.
;; Call from an event callback.  In an ancestor `:on-press-capture' callback the
;; target is the Host whose press callback ran; in any other callback it is the
;; callback's own Host.  HOST-REF is compared with `equal' against the target and
;; its committed Host ancestors, so a root shell can tell a press inside an open
;; panel from one on the surface around it.  Outside an event callback signal
;; `etaf-event-error'.
;;
;; Function: etaf-event-pointer-p ()
;;;###autoload (autoload 'etaf-event-pointer-p "lisp/etaf-events" nil nil)
;; Return non-nil when the current event came from a pointer button: a press
;; activated by a mouse or trackpad click.  Keyboard activation (RET or SPC)
;; returns nil.  Click-only policies, such as dismissing a modal when its
;; backdrop is clicked, use it so a key pressed while the modal has focus never
;; triggers them.  Outside an event callback signal `etaf-event-error'.
;;
;; Function: etaf-effect-scope (&key detached name)
;;;###autoload (autoload 'etaf-effect-scope "etaf" nil nil)
;; Create a Scope named NAME, owned by the current Scope unless DETACHED.
;; The parent disposes child scopes automatically. Without a parent, or when
;; DETACHED is non-nil, the caller must use `etaf-scope-stop` for cleanup.
;;
;; Function: etaf-error-boundary-run (function handler &key name)
;;;###autoload (autoload 'etaf-error-boundary-run "lisp/etaf-error-boundary" nil nil)
;; Run FUNCTION and handle its signaled error with HANDLER.
;;
;; HANDLER receives the raw condition object and its return value becomes the
;; boundary result.  NAME is accepted for caller diagnostics and does not change
;; control flow.  Errors signaled outside FUNCTION, or by HANDLER itself, are not
;; swallowed by this boundary.
;;
;; Component: etaf-error-boundary (&key fallback on-error name)
;; Isolate render, reactive update, lifecycle, and event errors in children.
;; Render children normally until an error occurs; on error (never `quit'),
;; dispose the broken child subtree, invoke optional ON-ERROR with
;; `(:error CONDITION :phase PHASE :name NAME)' (`PHASE' is `render', `update',
;; or `event'), and display FALLBACK (a View, string, nil for a default alert,
;; or a function `(INFO RESET)' returning a View whose zero-argument RESET
;; clears the error and remounts the children cleanly).  Errors signaled inside
;; FALLBACK itself are not caught by the already-tripped boundary.
;;
;; Error: etaf-event-error
;; Invalid ETAF Event
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Macro: etaf-define-keymap (name &rest body)
;;;###autoload (autoload 'etaf-define-keymap "lisp/etaf-keys-core" nil nil 'macro)
;; Define static native Emacs keymap NAME with single-source help metadata.
;; Leading `:parent', `:group' and `:doc' keywords configure inheritance and the
;; section heading shown in `etaf-help'; remaining `(KEY COMMAND [LABEL])'
;; forms bind named interactive commands directly on NAME.
;;
;; Variable: etaf-base-map
;; Lowest-priority base keymap inherited by ETAF workspace buffers.  Reserves
;; zero letters or digits against application or pane keymaps.
;;
;; Function: etaf-focus (&optional runtime host-ref)
;;;###autoload (autoload 'etaf-focus "lisp/etaf-events" nil t)
;; Move focus to HOST-REF in mounted RUNTIME and move point to its position.
;;
;; Function: etaf-keymap-reserved-events (keymap)
;;;###autoload (autoload 'etaf-keymap-reserved-events "lisp/etaf-keys-core" nil nil)
;; Return reserved interrupt events (`[escape]', `[?\C-g]') bound in KEYMAP.
;;
;; Function: etaf-direction (direction &optional runtime)
;;;###autoload (autoload 'etaf-direction "lisp/etaf-keys-workspace" nil t)
;; Move DIRECTION (`up', `down', `left' or `right') in mounted RUNTIME.
;;
;; Variable: etaf-key-standard-actions
;; Alist mapping standard semantic action slot keywords (`:refresh', `:theme',
;; `:search', `:close', `:palette', `:actions') to default key sequences.
;;
;; Variable: etaf-key-app-overrides
;; Alist of `(SCOPE . RULES)' remapping semantic slots or legacy `:keys'.
;;
;; Variable: etaf-direction-scheme
;; Base fallback direction scheme in `etaf-base-map': `arrows' or `vim'.
;;
;; Variable: etaf-key-control-directions
;; When non-nil (default t), unbound `C-n/p/b/f' run `etaf-direction'.
;;
;; Variable: etaf-key-edit-submit
;; Default submission key sequence in in-place text inputs (`"C-c C-c"').
;;
;; Variable: etaf-key-edit-cancel
;; Default cancel-and-restore key sequence in in-place text inputs (`"C-c C-k"').
;;
;; Variable: etaf-key-focus-echo
;; When non-nil (default t), echo a focused Host's `:help-echo' quietly.
;;
;; Variable: etaf-key-auto-ascii-on-navigation
;; When non-nil (default t), switch back to ASCII input on entering navigation.
;;
;; Hook: etaf-key-navigation-enter-hook
;; Abnormal hook run with `(RUNTIME)' when entering `navigation' state.
;;
;; Function: etaf-transient-begin (bindings &key keep-pred on-exit on-cancel prompt)
;;;###autoload (autoload 'etaf-transient-begin "lisp/etaf-keys-workspace" nil nil)
;; Install a transient keymap with unified `Escape' and `C-g' cancellation.
;;
;; Function: etaf-focus-next (&optional runtime)
;;;###autoload (autoload 'etaf-focus-next "lisp/etaf-events" nil t)
;; Focus the next visible Host in mounted RUNTIME.
;;
;; Function: etaf-focus-previous (&optional runtime)
;;;###autoload (autoload 'etaf-focus-previous "lisp/etaf-events" nil t)
;; Focus the previous visible Host in mounted RUNTIME.
;;
;; Function: etaf-focus-within (runtime host-ref &optional count)
;;;###autoload (autoload 'etaf-focus-within "lisp/etaf-events" nil nil)
;; Navigate inside HOST-REF's committed subtree in RUNTIME.
;;
;; Function: etaf-focusable (&rest attributes)
;;;###autoload (autoload 'etaf-focusable "lisp/etaf-behavior" nil nil)
;; Return a focusable Behavior from ATTRIBUTES.
;;
;; Function: etaf-focused-host-ref (&optional runtime)
;;;###autoload (autoload 'etaf-focused-host-ref "lisp/etaf-events" nil nil)
;; Return Ebox's current focus Host reference in mounted RUNTIME.
;;
;;
;;
;; Function: etaf-input-begin (runtime host-ref &rest options)
;;;###autoload (autoload 'etaf-input-begin "lisp/etaf-events" nil nil)
;; Start native editing of a mounted text Host's value; return a session.
;; Typed keys edit the value with ordinary Emacs commands, undo and input
;; methods while the Host keeps its layout, padding and borders and shows
;; each edit at once. OPTIONS are `ebox-input-begin''s :on-change, :on-leave,
;; :keymap and :local-variables. Publications continue; publishing the
;; session value into the Host is a no-op and another value replaces it.
;; Host, Runtime and single-session rules are errors.
;;
;; Function: etaf-input-text (session)
;;;###autoload (autoload 'etaf-input-text "lisp/etaf-events" nil nil)
;; Return a session's current property-free value, or nil once it ended.
;;
;; Function: etaf-input-end (session)
;;;###autoload (autoload 'etaf-input-end "lisp/etaf-events" nil nil)
;; End a session and return its value; the Host keeps displaying it.
;;
;; Function: etaf-input-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-input-active-p "lisp/etaf-events" nil nil)
;; Return a mounted Runtime's active input session, or nil.
;;
;; Function: etaf-input-move-direction (direction &optional runtime)
;;;###autoload (autoload 'etaf-input-move-direction "lisp/etaf-events" nil nil)
;; Move the active input session caret in DIRECTION (`left', `right', `up' or
;; `down') in mounted RUNTIME.  Return `moved', `boundary', or nil without an
;; active session.
;;
;; Function: etaf-passthrough-begin (runtime host-ref &rest options)
;;;###autoload (autoload 'etaf-passthrough-begin "lisp/etaf-events" nil nil)
;; Start a raw key passthrough session on mounted HOST-REF in RUNTIME.
;; OPTIONS are `ebox-passthrough-begin''s `:keymap' (required), `:on-leave' and
;; `:on-end'.  While active, ETAF scoped and framework-reserved keys yield to
;; `:keymap'.  Signals `etaf-event-error' when HOST-REF is missing, or
;; `ebox-input-error' on invalid options or an existing session.
;;
;; Function: etaf-passthrough-end (session)
;;;###autoload (autoload 'etaf-passthrough-end "lisp/etaf-events" nil nil)
;; End passthrough SESSION and return t, or nil when already ended.
;;
;; Function: etaf-passthrough-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-passthrough-active-p "lisp/etaf-events" nil nil)
;; Return a mounted Runtime's active passthrough session, or nil.
;;
;; Function: etaf-input-edit-command-add (command)
;;;###autoload (autoload 'etaf-input-edit-command-add "lisp/etaf-events" nil nil)
;; Add COMMAND to the commands that edit a native input session's text.
;; A command in this list that is bound in a session keymap edits the session
;; value; other session bindings run in the mounted buffer.  A value that is
;; not a command symbol signals `wrong-type-argument'.  Return the updated
;; list.
;;
;; Function: etaf-input-edit-command-remove (command)
;;;###autoload (autoload 'etaf-input-edit-command-remove "lisp/etaf-events" nil nil)
;; Remove COMMAND from the native input session's text-editing commands.
;; Return the updated list.
;;
;; Function: etaf-host-ref-bounds (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-bounds "lisp/etaf-events" nil nil)
;; Return live Ebox bounds for HOST-REF in mounted RUNTIME.
;; The (START . END) span runs from the Host's first visible painted cell to
;; the end of its last painted row.  A `:visibility hidden' Host in flow
;; reports its blank slot; the result is nil when the Host owns no cells.
;;
;; Function: etaf-host-ref-at (runtime &optional position predicate)
;;;###autoload (autoload 'etaf-host-ref-at "lisp/etaf-events" nil nil)
;; Return the explicit `:ref' of the innermost Host painted at POSITION
;; (default point) in mounted RUNTIME, walking outwards to enclosing Hosts.
;; PREDICATE, when non-nil, selects the first reference it accepts, so a list
;; can map point to its row (`etaf-host-ref-position' is the inverse).
;; Generated references are never returned; nil means no matching Host.
;;
;; Variable: etaf-cursor-follows-input-modality
;; Whether a mounted canvas hides its cursor after a pointer click.
;; Nil by default so a mounted buffer keeps Emacs's native blinking cursor
;; visible wherever point is placed by clicks or keyboard motion.  Set to
;; non-nil (globally or via `setq-local') to opt into hiding the cursor after
;; a pointer click until the next keyboard command; applications that want no
;; cursor at all should pass `:cursor nil' to `etaf-app-open'.
;;
;; Function: etaf-host-ref-size (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-size "lisp/etaf-events" nil nil)
;; Return the committed painted border-box size as (WIDTH-PIXELS . HEIGHT-ROWS).
;; RUNTIME must be mounted. Margins and neighbouring columns are excluded;
;; clipping reduces the result, and absent or wholly hidden Hosts return nil.
;; Read after layout to prepare resources; the query does not publish and is
;; not intended for per-frame polling.
;;
;; Function: etaf-host-ref-position (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-position "lisp/etaf-events" nil nil)
;; Return the first live Ebox position for HOST-REF in RUNTIME.
;;
;; Function: etaf-host-ref-live-p (runtime ref)
;;;###autoload (autoload 'etaf-host-ref-live-p "lisp/etaf-host-bridge" nil nil)
;; Total non-throwing predicate returning non-nil iff RUNTIME is a live
;; mounted `etaf-runtime' and REF resolves to a currently mounted Host node.
;;
;; Function: etaf-scroll-offset (runtime host-ref)
;;;###autoload (autoload 'etaf-scroll-offset "lisp/etaf-events" nil nil)
;; Return the scroll offset in lines of a Host with `:overflow scroll'.
;; RUNTIME must be mounted; an unknown HOST-REF signals an error.
;;
;; Function: etaf-scroll-to (runtime host-ref offset)
;;;###autoload (autoload 'etaf-scroll-to "lisp/etaf-events" nil nil)
;; Scroll a Host to OFFSET lines, `start' or `end'; return the clamped offset.
;; Combine `end' with the `:scroll-anchor end' style for chat and log views:
;; the Host then starts at and follows its last line until the user scrolls
;; away, and scrolling back to the end pins it again.
;;
;; Function: etaf-scroll-by (runtime host-ref delta)
;;;###autoload (autoload 'etaf-scroll-by "lisp/etaf-events" nil nil)
;; Scroll a Host by DELTA lines (negative scrolls up); return the new offset.
;;
;; Function: etaf-scroll-viewport (runtime delta)
;;;###autoload (autoload 'etaf-scroll-viewport "lisp/etaf-events" nil nil)
;; Scroll the active reading viewport in mounted RUNTIME by DELTA lines
;; (negative scrolls up): scrolls any enclosing scrollable Host at point first,
;; then falls back to scrolling the window displaying RUNTIME's buffer.
;; Return DELTA.
;;
;; Function: etaf-scroll-into-view (runtime host-ref &optional align)
;;;###autoload (autoload 'etaf-scroll-into-view "lisp/etaf-events" nil nil)
;; Scroll every scrolling Host around HOST-REF by the least distance that
;; shows it, for example a keyboard-selected row; return HOST-REF.  ALIGN
;; `start' or `end' puts the Host's top on a scroller's first line or its
;; bottom on the last line instead, for example to keep the reader's row in
;; place after older rows are prepended.  Window scrolling and point stay
;; with the caller.
;;
;; Function: etaf-inject (key &optional default (required-p nil required-p-supplied-p))
;;;###autoload (autoload 'etaf-inject "etaf" nil nil)
;; Return the nearest provided value for KEY.
;;
;; DEFAULT is returned when KEY is absent.  When REQUIRED-P is non-nil, absence
;; signals an error.  The optional third argument is explicit so a provided nil
;; can be distinguished from a missing dependency.
;;
;; Function: etaf-mount (buffer-or-name view &optional options)
;;;###autoload (autoload 'etaf-mount "lisp/etaf-runtime" nil nil)
;; Mount normalized VIEW into BUFFER-OR-NAME and return its buffer.
;; The mounted buffer preserves Emacs's native cursor across pointer clicks
;; and keyboard motion by default (`etaf-cursor-follows-input-modality' is nil,
;; or set to non-nil to hide the cursor on pointer clicks until the next
;; keyboard command).  A text input sets its own `cursor-type' while it edits,
;; and the caller's cursor state returns on unmount.
;; OPTIONS may provide `:viewport-width', `:viewport-height', `:observer',
;; `:text-selection' (t to enable native Emacs mark and pointer selection),
;; `:meta' (a Runtime metadata plist of static values, refs, computeds or
;; zero-argument functions), and `:renderer' (`text' or nil by default,
;; `auto', `gpu', or `gpu-mock' to select the optional `etaf-gpu' paint-target
;; backend).
;;
;; Function: etaf-node (tag props children &optional named-slots)
;;;###autoload (autoload 'etaf-node "etaf" nil nil)
;; Construct one typed View node from evaluated ordinary Elisp values.
;; TAG is an exact Host or Component registry symbol.  PROPS is a keyword plist,
;; CHILDREN is a list of typed View children, and NAMED-SLOTS is a Component-only
;; alist from stable slot symbols to typed child lists.
;;
;; Hosts also accept Ebox native :help-echo (string, native three-argument
;; help function, or nil), :pointer (Ebox pointer symbol or nil), and
;; :hover-style (Ebox color/text-decoration paint plist or nil). These are
;; inherited capabilities, including through Component root attributes;
;; explicit nil blocks inheritance. Ebox validates and paints them. They do
;; not create an activation boundary or an ETAF hover event/state.
;;
;; A Host with `:sticky top' (or nil) mirrors its first row into a displaying
;; window's header line once that window scrolls completely past the Host's
;; lines (`window-start' reaches the line after the Host), without moving
;; `window-start', so the original row and mirror never appear simultaneously.
;; A primary mouse click on a mirrored cell runs that cell's press binding at
;; its buffer position; the mirror refreshes on commits, retained Host updates
;; and refits, and clears completely on unmount.  One Host per Runtime is
;; sticky (the last committed one wins); the Runtime owns `header-line-format'
;; in its buffer only while a sticky Host is mounted.  Because Emacs's header
;; line is a single-row, buffer-width strip that cannot hold point, keyboard
;; focus or native text input, use `:sticky top' only for lightweight
;; single-row headers in natively scrolling buffers; lay out fixed interactive
;; toolbars as a non-scrolling sibling above an `:overflow scroll' viewport.
;;
;; A Host with `:translate' declares a translation hint for extensions such
;; as `etaf-translate': nil inherits from ancestors, t or `yes' marks the
;; Host translatable, `no' excludes the Host and its subtree, and `content'
;; marks a primary content region.  Unsupported values signal
;; `etaf-renderer-error'.
;;
;; Keyboard operation is declared on Hosts.  `:keys' is a list of
;; (KEY COMMAND [LABEL]) entries: KEY is a key or key sequence as a `kbd'
;; string or vector, COMMAND a function called with no
;; arguments (interactively when it is a command), and LABEL names it in
;; `etaf-palette'.  COMMAND runs like a keymap binding, outside any batch:
;; each write publishes, so it can move to or begin input on a Host it just
;; revealed; wrap several writes in `etaf-batch' to publish them once.  A key works while focus, or point
;; when nothing is focused or a command moved point out of the focused Host,
;; is inside the Host; the nearest Host binding it
;; wins, disabled Hosts contribute nothing, and Host keys precede the buffer's
;; own keymaps.  Keys fall through to them when no Host binds them or a native
;; input session is active.  Applications declare their keys on the root Host
;; rather than installing keymaps of their own.  A pointer event, such as a
;; wheel turn, resolves from the Host under the pointer, so a pane can bind
;; `<wheel-up>' for itself and an unbound wheel still scrolls natively.  RET
;; activates a nearer enabled Host with a press handler before an enclosing
;; Host's RET entry, so a focused control keeps activation while the root
;; binds RET for its selection.  A sequence such as "C-c C-u" shares its prefix with the buffer's
;; maps; it may not start with a printing key, and one key cannot both run a
;; command and start a sequence anywhere in the Runtime (a render error).
;; Native command objects retain only weak references to their Runtime and
;; callback owners, so command history does not keep a disposed application
;; alive. Invoking a command after its mount ends signals `user-error'.
;; Component root `:keys' put the caller's entries first.
;; `:help' contributes a string or list of strings to the scoped help as
;; read-only usage notes, not a second key inventory.  Bindings and their
;; labels come from :keys or effective local keymaps.
;; `:region' declares a user-addressable functional range on a Host: a
;; plist whose `:id' is the stable identity, `:label' the display name,
;; `:key' one hint character, `:enter' the default entry Host reference,
;; and `:neighbors' a plist mapping `:left'/`:right'/`:up'/`:down' to
;; region ids.  Regions nest by Host ancestry.  `M-g' opens region
;; selection in a Runtime buffer: a hint key focuses the region's effective
;; entry and an arrow key moves to the adjacent region; `etaf-pane-focus'
;; performs the same jump for application direct keys.  The selector entry
;; is framework-reserved and cannot be rebound through `:keys'.  Arrows and,
;; under the optional `vim' scheme, `h'/`j'/`k'/`l' run `etaf-direction': a
;; Host declares `:on-direction', a function called with the direction symbol
;; that returns `handled', `hold' or `release'.  `handled' and `hold' stop
;; there; `release' continues to the separator or slider step, the movement
;; inside the surrounding region and the adjacent-region boundary.  Tab and
;; S-Tab move between the focus stops of the current keyboard scope.  Arrow keys, Tab,
;; `?', Escape, `M-g' and `C-g' are framework-reserved; express direction
;; behavior through `:on-direction' instead of binding them.
;; `:focus-scope local' establishes a non-modal keyboard boundary.
;; While focus or the point fallback is inside it, the nearest local or modal
;; boundary contains :keys, :on-dismiss, :on-direction, :on-help-open, Tab,
;; direction/edge navigation, region selection, help and palette controls.
;; Unbound printing keys are ignored rather than invoking an enclosing Host
;; or buffer action; an unhandled Escape is ignored too.  Native editing
;; still owns its keys.  A focused local subtree remains authoritative even
;; when point moves outside it; only a real focus change leaves that layer.
;; Pointer and explicit focus/region jumps can leave a local boundary;
;; no second focus or application-mode state is created.
;; Combine a local boundary's :on-dismiss with an explicit focus destination
;; to return to its host without disposing the application.  A :region on
;; the same Host restores its last eligible control on reentry.
;; `:focus-scope modal' additionally traps focus in an open Host such as
;; a dialog; outer keys are unreachable while it is visible, and printing
;; keys nothing in it binds are ignored instead of reaching the buffer's
;; keymaps.  `?' opens read-only `etaf-help'; the nearest :on-help-open callback
;; can prepare the application before a new opening.  `:on-dismiss'
;; runs for Escape when no nearer Host binds it; the key layer searches
;; outward for the nearest enabled dismiss handler within the keyboard scope.
;; One press runs one handler regardless of its return value.  An inner
;; temporary state supplies a handler only while that state needs dismissal.
;; `:focus-group' vertical, horizontal or grid makes its focusable descendants
;; one Tab stop; arrows and
;; C-n/C-p/C-b/C-f move within it and then spatially to the nearest stop, and
;; entering it returns to the remembered or aria-selected member.  Arrow keys
;; on a focused Host with role separator or slider and :on-drag step it by
;; one cell along its :aria-orientation.  `:on-focus-enter' lets a region
;; such as a window activate when keyboard focus enters it.
;;
;; Error: etaf-observer-error
;; Invalid ETAF observer operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-on-mounted (callback)
;;;###autoload (autoload 'etaf-on-mounted "lisp/etaf-txn" nil nil)
;; Run CALLBACK after the current Component is first published.
;;
;; Function: etaf-on-unmounted (callback)
;;;###autoload (autoload 'etaf-on-unmounted "lisp/etaf-txn" nil nil)
;; Run CALLBACK when the current Component is disposed.
;;
;; Function: etaf-on-updated (callback)
;;;###autoload (autoload 'etaf-on-updated "lisp/etaf-txn" nil nil)
;; Run CALLBACK after the current Component participates in an update.
;;
;; Function: etaf-performance-call-operation (runtime kind label function)
;;;###autoload (autoload 'etaf-performance-call-operation "lisp/etaf-performance" nil nil)
;; Call FUNCTION as KIND and LABEL through RUNTIME's operation boundary.
;;
;; Function: etaf-performance-clear ()
;;;###autoload (autoload 'etaf-performance-clear "lisp/etaf-performance" nil t)
;; Clear completed and unfinished performance records.
;;
;; Function: etaf-performance-copy-report ()
;;;###autoload (autoload 'etaf-performance-copy-report "lisp/etaf-performance" nil t)
;; Copy all retained performance records to the kill ring.
;;
;; Function: etaf-performance-environment-data ()
;;;###autoload (autoload 'etaf-performance-environment-data "lisp/etaf-performance" nil nil)
;; Return the environment snapshot used to interpret latency records.
;;
;; Function: etaf-performance-export (file)
;;;###autoload (autoload 'etaf-performance-export "lisp/etaf-performance" nil t)
;; Export all retained performance records to FILE.
;;
;; When called interactively, suggest a timestamped `.eld' file.  Refuse to
;; overwrite an existing file.
;;
;; Variable: etaf-performance-max-records
;; Maximum completed operations retained by the recorder.
;;
;; Function: etaf-performance-mode (&optional arg)
;;;###autoload (autoload 'etaf-performance-mode "lisp/etaf-performance" nil t)
;; Record operations for the Runtime mounted in the current buffer.
;;
;; This is a minor mode.  If called interactively, toggle the
;; `ETAF-Performance mode' mode.  If the prefix argument is positive,
;; enable the mode, and if it is zero or negative, disable the mode.
;;
;; If called from Lisp, toggle the mode if ARG is `toggle'.  Enable the
;; mode if ARG is nil, omitted, or is a positive number.  Disable the mode
;; if ARG is a negative number.
;;
;; To check whether the minor mode is enabled in the current buffer,
;; evaluate the variable `etaf-performance-mode'.
;;
;; The mode's hook is called both when the mode is enabled and when it is
;; disabled.
;;
;; Function: etaf-performance-operation-buffer-name (x)
;;;###autoload (autoload 'etaf-performance-operation-buffer-name "lisp/etaf-performance" nil nil)
;; Return the buffer name recorded for performance operation X.
;;
;; Function: etaf-performance-operation-elapsed (x)
;;;###autoload (autoload 'etaf-performance-operation-elapsed "lisp/etaf-performance" nil nil)
;; Access slot "elapsed" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-gc-count (x)
;;;###autoload (autoload 'etaf-performance-operation-gc-count "lisp/etaf-performance" nil nil)
;; Access slot "gc-count" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-gc-elapsed (x)
;;;###autoload (autoload 'etaf-performance-operation-gc-elapsed "lisp/etaf-performance" nil nil)
;; Access slot "gc-elapsed" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-id (x)
;;;###autoload (autoload 'etaf-performance-operation-id "lisp/etaf-performance" nil nil)
;; Access slot "id" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-kind (x)
;;;###autoload (autoload 'etaf-performance-operation-kind "lisp/etaf-performance" nil nil)
;; Access slot "kind" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-label (x)
;;;###autoload (autoload 'etaf-performance-operation-label "lisp/etaf-performance" nil nil)
;; Access slot "label" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-p (x)
;;;###autoload (autoload 'etaf-performance-operation-p "lisp/etaf-performance" nil nil)
;;
;;
;; Function: etaf-performance-operation-runtime-id (x)
;;;###autoload (autoload 'etaf-performance-operation-runtime-id "lisp/etaf-performance" nil nil)
;; Access slot "runtime-id" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-stage-summary (operation)
;;;###autoload (autoload 'etaf-performance-operation-stage-summary "lisp/etaf-performance" nil nil)
;; Summarize flat provider stages in OPERATION by category.
;;
;; Each result contains `:category', `:count', and `:duration-ms'.  Provider
;; durations may overlap and are therefore never presented as exclusive time.
;;
;; Function: etaf-performance-operation-stages (x)
;;;###autoload (autoload 'etaf-performance-operation-stages "lisp/etaf-performance" nil nil)
;; Access slot "stages" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-status (x)
;;;###autoload (autoload 'etaf-performance-operation-status "lisp/etaf-performance" nil nil)
;; Access slot "status" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-records (&optional runtime-id)
;;;###autoload (autoload 'etaf-performance-records "lisp/etaf-performance" nil nil)
;; Return newest-first immutable snapshots of completed records.
;; When RUNTIME-ID is non-nil, select only that integer observer report identity,
;; as exposed by `etaf-performance-operation-runtime-id'.  This also selects
;; historical records after unmount or reuse of a buffer name.  Omitted or nil
;; RUNTIME-ID selects all retained records.
;;
;; Function: etaf-performance-report-data (&optional (records (etaf-performance-records)))
;;;###autoload (autoload 'etaf-performance-report-data "lisp/etaf-performance" nil nil)
;; Return a detached portable report for completed RECORDS. Omitted RECORDS
;; selects retained records; explicit nil selects none. The versioned plist
;; includes :format-version, :environment, :summary and :operations. Operations
;; identify :id, :runtime-id and :buffer-name and contain flat :stages with
;; :provider, :stage, :duration-ms and provider :metadata. Nested provider
;; durations may overlap. This read-only operation does not clear recordings,
;; install observers, change the Runtime or invoke recorded application code.
;;
;; Function: etaf-performance-show ()
;;;###autoload (autoload 'etaf-performance-show "lisp/etaf-performance" nil t)
;; Show retained ETAF operations and stages in a tabulated panel.
;;
;; Function: etaf-performance-stage-category (x)
;;;###autoload (autoload 'etaf-performance-stage-category "lisp/etaf-performance" nil nil)
;; Access slot "category" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-duration (x)
;;;###autoload (autoload 'etaf-performance-stage-duration "lisp/etaf-performance" nil nil)
;; Access slot "duration" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-metadata (x)
;;;###autoload (autoload 'etaf-performance-stage-metadata "lisp/etaf-performance" nil nil)
;; Access slot "metadata" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-name (x)
;;;###autoload (autoload 'etaf-performance-stage-name "lisp/etaf-performance" nil nil)
;; Access slot "name" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-provider (x)
;;;###autoload (autoload 'etaf-performance-stage-provider "lisp/etaf-performance" nil nil)
;; Access slot "provider" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-status (x)
;;;###autoload (autoload 'etaf-performance-stage-status "lisp/etaf-performance" nil nil)
;; Access slot "status" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-start (runtime)
;;;###autoload (autoload 'etaf-performance-start "lisp/etaf-performance" nil nil)
;; Attach the recorder to mounted RUNTIME and return RUNTIME.
;;
;; Attachment is idempotent for this recorder.  A Runtime already owned by a
;;   different observer is rejected rather than replaced.
;;
;; Function: etaf-performance-stop (runtime)
;;;###autoload (autoload 'etaf-performance-stop "lisp/etaf-performance" nil nil)
;; Detach this recorder from RUNTIME and return RUNTIME.
;;
;; If another observer replaced the recorder sink, leave that observer intact.
;;
;; Function: etaf-performance-summary (&optional (records (etaf-performance-records)))
;;;###autoload (autoload 'etaf-performance-summary "lisp/etaf-performance" nil nil)
;; Summarize completed RECORDS by operation kind and label.
;; Omitted RECORDS selects all retained records; explicit nil selects none.
;;
;; Macro: etaf-performance-with-operation ((runtime kind label) &rest body)
;;;###autoload (autoload 'etaf-performance-with-operation "lisp/etaf-performance" nil nil 'macro)
;; Evaluate BODY through RUNTIME's canonical operation boundary.
;;
;; Function: etaf-local-ref (name)
;;;###autoload (autoload 'etaf-local-ref "lisp/etaf-txn" nil nil)
;; During Component setup, obtain a stable opaque Host reference for NAME,
;; a non-nil symbol or string. Equal names share a handle only within one
;; retained instance. Pass it to :ref and Host query, focus or event APIs;
;; expose it to callers explicitly when needed. It is neither state nor a key.
;; Only a committed Host resolves: failure preserves its previous target,
;; removal makes bounds/position queries return nil, and a new instance gets
;; a new handle. Calls outside setup or with invalid names signal
;; `etaf-component-definition-error`.
;;
;; Function: etaf-prop (name)
;;;###autoload (autoload 'etaf-prop "lisp/etaf-txn" nil nil)
;; Return the current Component's stable read-only reactive input NAME.
;; Call during setup, then read with `etaf-value` in computed getters or watches.
;; NAME is a declared prop name or keyword; defaults are included. Plain prop
;; variables remain snapshots. Fine-grained bindings that read the prop update
;; only their own Host; watchers run in the same commit.
;; The Component owns the source; reads after disposal signal an error.
;;
;; Function: etaf-provide (key value)
;;;###autoload (autoload 'etaf-provide "etaf" nil nil)
;; Provide VALUE under stable Context KEY to the current subtree.
;;
;; Error: etaf-reactive-error
;; Invalid ETAF reactive operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-ref (initial-value &key test name)
;;;###autoload (autoload 'etaf-ref "etaf" nil nil)
;; Create a writable shallow reactive cell containing INITIAL-VALUE.
;; Lists, vectors, hash tables, records, functions and editor handles compare by
;; identity; other values use equal. Replacing an object notifies dependents
;; even when its contents match.
;;
;; TEST optionally compares old and new values.  NAME is used in diagnostics.
;;
;; Function: etaf-ref-p (x)
;;;###autoload (autoload 'etaf-ref-p "etaf" nil nil)
;;
;;
;; Function: etaf-refit (&optional runtime window)
;;;###autoload (autoload 'etaf-refit "lisp/etaf-runtime" nil nil)
;; Refit a mounted Runtime to the display window's current viewport size.
;; RUNTIME defaults to the Runtime of the current buffer, and WINDOW to the
;; window showing that buffer.  The width is the renderer's display-safe window
;; width, so the result matches what the renderer itself uses after a resize.
;; Return (WIDTH . HEIGHT) in pixels and lines, or nil when there is no mounted
;; Runtime or live window, which makes a call from a window-change hook a safe
;; no-op.  The framework already refits every mounted Runtime once a window
;; resize settles (see `etaf-runtime-viewport'), so call this only for windows
;; the resize notification does not cover, such as a buffer mounted before the
;; window manager displayed it.
;;
;; Function: etaf-render (view)
;;;###autoload (autoload 'etaf-render "lisp/etaf-runtime" nil nil)
;; Lower normalized VIEW to one atomic canonical Ebox input.
;; Host class/id, non-nil role and explicitly supplied aria-* attributes reach
;; Ebox selector subjects. ARIA nil remains a present nil attribute; comparison
;; uses ECSS value formatting. Ebox derives the disabled state from the same
;; :disabled interaction input used for focus and activation protection.
;; Selector relationships follow the rendered Host tree. Use Ebox's public
;; selector queries on the result; :selector-attributes and :selector-state
;; are adapter facts and cannot be supplied as View properties.
;;
;; This pure entry supports stateless Components.  Stateful Components require a
;;   Runtime because their setup Scope must have a lifecycle owner.
;;
;; Error: etaf-render-side-effect-error
;; ETAF render must be side-effect free
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Error: etaf-renderer-error
;; ETAF rendering error
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-runtime-buffer (x)
;;;###autoload (autoload 'etaf-runtime-buffer "lisp/etaf-txn" nil nil)
;; Access slot "buffer" of `etaf-runtime' struct X.
;;
;; Function: etaf-current-runtime ()
;;;###autoload (autoload 'etaf-current-runtime "lisp/etaf-txn" nil nil)
;; Return the Runtime that owns the current setup, lifecycle, or event
;; callback, or nil outside a Runtime operation.  Lifecycle code that needs
;; the mounted buffer must use `(etaf-runtime-buffer
;; (etaf-current-runtime))`; `current-buffer' is the caller's buffer and is
;; not guaranteed to be the mounted target when `etaf-mount' receives a name.
;;
;;
;; Error: etaf-runtime-error
;; ETAF runtime error
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-runtime-flush (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-flush "lisp/etaf-runtime" nil nil)
;; Settle mounted RUNTIME's pending reactive work and return its revision.
;; Work that a failed update discarded is retried with it.
;; Inside `etaf-call-with-batch' or a running commit the pending work stays
;; deferred to that boundary and the current revision is returned.
;; RUNTIME defaults to the Runtime of the current buffer.
;;
;; Function: etaf-runtime-revision (runtime)
;;;###autoload (autoload 'etaf-runtime-revision "lisp/etaf-txn" nil nil)
;; Return RUNTIME's committed revision, an integer that increases once for
;; every commit that changed its buffer (ordinary reactive work, Host content
;; or geometry updates, and `etaf-runtime-refit' or `etaf-refit' calls that
;; changed the layout).  Tests and benchmarks compare revisions
;; to observe that a change was published.
;;
;; Function: etaf-runtime-update-report (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-update-report "lisp/etaf-runtime" nil nil)
;; Return the last buffer update report of mounted RUNTIME, or nil.
;; The plist is the engine's flush report for the last commit: its strategy,
;; the edited range count, the line count, the ranges and the flush counter.
;; RUNTIME defaults to the Runtime of the current buffer; a non-mounted
;; Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-input-finisher (runtime finisher)
;;;###autoload (autoload 'etaf-runtime-set-input-finisher "lisp/etaf-runtime" nil nil)
;; Set mounted RUNTIME's native input session finisher to FINISHER or nil.
;; The catalog's in-place text input registers a function while its session
;; is open; the framework runs it before a `press' dispatches to a Host
;; other than the edited Host, its descendants and the nearest Host framing
;; it, so a press elsewhere leaves the editing session.  FINISHER receives
;; RUNTIME and should finish the session with the application's own
;; keep/edit policy.  Setting nil removes
;; it.  A non-mounted Runtime or a non-function FINISHER signals an error.
;;
;; Function: etaf-runtime-input-finisher (x)
;;;###autoload (autoload 'etaf-runtime-input-finisher "lisp/etaf-txn" nil nil)
;; Access slot "input-finisher" of `etaf-runtime' struct X.
;;
;; Function: etaf-runtime-for-buffer (buffer-or-name)
;;;###autoload (autoload 'etaf-runtime-for-buffer "lisp/etaf-txn" nil nil)
;; Return the live Runtime mounted in BUFFER-OR-NAME, or nil.
;;
;; Function: etaf-runtime-handler-entries (runtime)
;;;###autoload (autoload 'etaf-runtime-handler-entries "lisp/etaf-host-bridge" nil nil)
;; Return committed handler contribution entries for RUNTIME.
;;
;; Function: etaf-runtime-host-ancestries (runtime host-refs)
;;;###autoload (autoload 'etaf-runtime-host-ancestries "lisp/etaf-host-bridge" nil nil)
;; Return committed semantic ancestries for HOST-REFS in RUNTIME.
;; The result is a hash table mapping each found reference to its lineage list
;; (REF PARENT-REF ... ROOT-REF).  Missing references are absent.  Callers use
;; it for overlapping hit tests; the lookup walks the retained Host parents.
;;
;; Function: etaf-runtime-host-props-entries (runtime)
;;;###autoload (autoload 'etaf-runtime-host-props-entries "lisp/etaf-host-bridge" nil nil)
;; Return committed Host contribution entries for RUNTIME.
;;
;; Function: etaf-runtime-host-props-for (runtime host-ref)
;;;###autoload (autoload 'etaf-runtime-host-props-for "lisp/etaf-host-bridge" nil nil)
;; Return committed semantic Host props for HOST-REF in RUNTIME.
;; The plist spine is fresh; contained values preserve identity and are
;; read-only. Later geometry publication does not replace fields in this copy.
;;
;; Function: etaf-runtime-update-host-content (runtime host-ref content)
;;;###autoload (autoload 'etaf-runtime-update-host-content "lisp/etaf-events" nil nil)
;; Replace HOST-REF's published content with CONTENT in mounted RUNTIME.
;;
;; This is the content half of the retained Host display boundary, next to
;; `etaf-runtime-update-host-geometry'.  CONTENT is a string, published as the
;; Host's text, or an image object as returned by `create-image', published as
;; one image cell showing that image at its own size; a caller that keeps a
;; fixed-size Host live with per-frame images (video, charts, captures) passes
;; a new image object per update. Strings retain caller-owned display
;; properties, including image slices. Use a Text Host for changing media:
;; replacing a Box's content changes its child structure instead.
;; The update replaces only the addressed Host
;; and publishes once through Ebox, so a caller whose controlled state changed
;; one value skips an ordinary ETAF publication.  The next ordinary publication
;; must render the same content, or the retained Host is reconciled to it.  A
;; committed update returns t.  Unknown Hosts, unmounted Runtimes, CONTENT that
;; is neither a string nor an image, and Hosts whose retained node cannot hold
;; content signal `etaf-runtime-error' without a partial update. Emacs builds
;; without native image support accept strings only; rejected values still
;; signal the same public error without changing the published content.
;;
;; Function: etaf-runtime-update-host-contents (runtime updates)
;;;###autoload (autoload 'etaf-runtime-update-host-contents "lisp/etaf-events" nil nil)
;; Replace several HOST-REF contents in one retained Ebox publication.
;;
;; UPDATES is an alist of committed Host references to replacement strings or
;; image objects.  Every target validates before the first replacement, so a
;; caller keeping several small contents live (text and frames together)
;; publishes once per change instead of once per node.  A committed update
;; returns t.  Invalid targets or updates, unmounted Runtimes, active Ebox
;; transactions, and rejected content signal `etaf-runtime-error' without a
;; partial update.
;;
;; Function: etaf-runtime-update-host-geometry (runtime host-ref &rest geometry)
;;;###autoload (autoload 'etaf-runtime-update-host-geometry "lisp/etaf-events" nil nil)
;; Set HOST-REF's position, size or layer properties in mounted RUNTIME.
;; GEOMETRY is a plist of style properties such as :left, :top, :width,
;; :height and :z-index.  Only the Host's relayout boundary is laid out and
;; its changed buffer region rewritten.  This is a display projection boundary for a
;; caller's already-updated controlled state: it does not change Component
;; props or implement window policy.  The next ordinary ETAF publication must
;; provide the same values, or the retained Host will be reconciled to that
;; publication.  A committed update returns t.  Invalid targets or geometry,
;; unmounted Runtimes, active Ebox transactions, and rejected geometry signal
;; `etaf-runtime-error' without a partial update.
;;
;; Function: etaf-runtime-update-host-geometries (runtime updates)
;;;###autoload (autoload 'etaf-runtime-update-host-geometries "lisp/etaf-events" nil nil)
;; Apply several HOST-REF/GEOMETRY pairs in one retained Ebox publication.
;; UPDATES is an alist whose keys are committed Host references and whose values
;; are geometry plists.  All targets validate before the batch starts and the
;; updates publish as one buffer write.  A committed update returns t.  Invalid
;; targets or updates, unmounted Runtimes, active Ebox transactions, and
;; rejected geometry signal `etaf-runtime-error' without a partial update.
;;
;; Hook: etaf-runtime-mount-functions
;; Hook run with one argument, RUNTIME, after `etaf-mount' publishes its initial View.
;; Individual observer errors are isolated so one observer cannot prevent other
;; observers or the mount from completing.
;;
;; Hook: etaf-runtime-after-commit-functions
;; Hook run with one argument, RUNTIME, after a mounted Runtime commits an
;; application change.  Presentation-only flushes and the initial mount do not
;; run this hook.  Individual observer errors are isolated.
;;
;; Hook: etaf-runtime-unmount-functions
;; Hook run with one argument, RUNTIME, when a mounted Runtime begins unmounting,
;; before its retained segments and buffer bindings are released.  Individual
;; observer errors are isolated.
;;
;; Hook: etaf-runtime-after-flush-functions
;; Hook run with one argument, RUNTIME, after an Ebox flush completes on a
;; mounted Runtime outside presentation-only mutations (including scroll-offset
;; changes inside `:overflow scroll' containers and viewport refits).
;; Individual observer errors are isolated.
;;
;; Hook: etaf-runtime-meta-change-functions
;; Hook run with `(RUNTIME META)' when a mounted Runtime's resolved metadata
;; plist changes.  Individual observer errors are isolated.
;;
;; Hook: etaf-runtime-focus-change-functions
;; Hook run with `(RUNTIME PREV-HOST-ID NEXT-HOST-ID)' when logical Host focus
;; changes in a mounted Runtime.  Individual observer errors are isolated.
;;
;; Function: etaf-runtime-meta (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-meta "lisp/etaf-presentation" nil nil)
;; Return a detached copy of mounted RUNTIME's resolved metadata plist, or nil.
;; RUNTIME defaults to the active or current-buffer Runtime.  An unmounted
;; Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-meta (runtime meta)
;;;###autoload (autoload 'etaf-runtime-set-meta "lisp/etaf-presentation" nil nil)
;; Set mounted RUNTIME's metadata plist to META and return the resolved plist.
;; META is nil or a proper plist whose values may be static data, `etaf-ref',
;; `etaf-computed' or zero-argument functions.  Reactive updates notify
;; `etaf-runtime-meta-change-functions'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-host-tree (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-host-tree "lisp/etaf-presentation" nil nil)
;; Return the committed application Host tree of mounted RUNTIME as read-only data.
;; RUNTIME defaults to the active or current-buffer Runtime.  Each node is a
;; plist with `:id', `:ref', `:tag', `:text', `:props', `:geometry' and
;; `:children'.  Transient surfaces, overlays and attached presentation
;; companions are excluded, and `:text' always holds the application's
;; authoritative text even when a presentation overrides or decorates display.
;; An unmounted Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-host-geometries (runtime host-ids)
;;;###autoload (autoload 'etaf-runtime-host-geometries "lisp/etaf-presentation" nil nil)
;; Return live geometry and visibility for integer HOST-IDS in mounted RUNTIME.
;; Returns an alist of `(HOST-ID . PLIST)' entries holding `:x', `:y', `:width',
;; `:height', `:clip-top', `:clip-bottom' and `:visible-p'.  `:y' reflects all
;; enclosing `:overflow scroll' offsets and `:clip-top'/`:clip-bottom' intersect
;; clipping ancestors with the displaying window.  An unmounted Runtime or
;; non-list HOST-IDS signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-trigger-host-press (runtime host-id)
;;;###autoload (autoload 'etaf-runtime-trigger-host-press "lisp/etaf-presentation" nil nil)
;; Dispatch an enabled `press' event on committed integer HOST-ID in RUNTIME.
;; Return non-nil when dispatched, or nil when HOST-ID is absent or carries no
;; enabled `:on-press' handler.  An unmounted Runtime or non-integer HOST-ID
;; signals `etaf-runtime-error'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-focus-host (runtime host-id)
;;;###autoload (autoload 'etaf-runtime-focus-host "lisp/etaf-presentation" nil nil)
;; Move logical focus to committed integer HOST-ID in mounted RUNTIME.
;; Return non-nil when focused, or nil when absent or ineligible.  An unmounted
;; Runtime or non-integer HOST-ID signals `etaf-runtime-error'.  Forbidden
;; during rendering.
;;
;; Function: etaf-runtime-scroll-host-into-view (runtime host-id &optional align)
;;;###autoload (autoload 'etaf-runtime-scroll-host-into-view "lisp/etaf-presentation" nil nil)
;; Scroll enclosing scrollers (and displaying Emacs window when needed) in
;; mounted RUNTIME so committed integer HOST-ID is visible.  ALIGN is nil,
;; `start' or `end'.  Return non-nil when HOST-ID was live.  Invalid arguments
;; signal `etaf-runtime-error'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-host-text-offset-at (runtime &optional position)
;;;###autoload (autoload 'etaf-runtime-host-text-offset-at "lisp/etaf-presentation" nil nil)
;; Return text Host offset and active region info at POSITION in RUNTIME, or
;; nil when POSITION (default point) is not on a text Host.  Returns a plist
;; `(:id HOST-ID :offset CHAR-OFFSET :text TEXT :region REGION)'.  An unmounted
;; Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-overlay (runtime key view &optional origin)
;;;###autoload (autoload 'etaf-runtime-set-overlay "lisp/etaf-presentation" nil nil)
;; Mount, patch in place, or clear named root-layer overlay KEY with VIEW in
;; mounted RUNTIME without remounting application Components or firing
;; `etaf-runtime-after-commit-functions'.  KEY is a non-nil symbol; nil VIEW
;; removes KEY.  VIEW inherits ORIGIN's (or root's) Context and Theme.  Return
;; non-nil when changed.  Forbidden during rendering.
;;
;; Function: etaf-runtime-clear-overlay (runtime &optional key)
;;;###autoload (autoload 'etaf-runtime-clear-overlay "lisp/etaf-presentation" nil nil)
;; Remove named root-layer overlay KEY (or all overlays when KEY is nil) in
;; mounted RUNTIME and return the number removed.  Forbidden during rendering.
;;
;; Function: etaf-runtime-set-key-layer (runtime key entries &optional label priority)
;;;###autoload (autoload 'etaf-runtime-set-key-layer "lisp/etaf-keys" nil nil)
;; Register or replace extension key layer KEY on mounted RUNTIME.  ENTRIES is
;; a list of `(KEY-DESC COMMAND [LABEL])' items; nil removes KEY.  Resolved
;; strictly below Host `:keys' and framework defaults, outside local/modal
;; boundaries.  Reserved keys signal `etaf-runtime-error'.  Returns active key
;; descriptions.  Forbidden during rendering.
;;
;; Function: etaf-runtime-clear-key-layer (runtime &optional key)
;;;###autoload (autoload 'etaf-runtime-clear-key-layer "lisp/etaf-keys" nil nil)
;; Remove extension key layer KEY (or all when nil) from mounted RUNTIME and
;; return the count removed.  Forbidden during rendering.
;;
;; Function: etaf-runtime-set-dismiss-handler (runtime handler)
;;;###autoload (autoload 'etaf-runtime-set-dismiss-handler "lisp/etaf-keys" nil nil)
;; Set mounted RUNTIME's fallback Escape dismiss HANDLER (function or nil).
;; Inner Host `:on-dismiss' callbacks and scope boundaries still take priority;
;; native `C-g' stays unbound.
;;
;; Function: etaf-runtime-set-host-presentation (runtime host-id key spec)
;;;###autoload (autoload 'etaf-runtime-set-host-presentation "lisp/etaf-presentation" nil nil)
;; Attach or update keyed presentation SPEC owned by non-nil symbol KEY on
;; integer HOST-ID in mounted RUNTIME.  SPEC is nil (clear KEY on HOST-ID) or a
;; plist with `:mode' (`decorate', `override', `companion-inside',
;; `companion-after' or `companion-beside'), optional integer `:priority'
;; (default 50), and mode payload (`:spans' / `:face' for `decorate', `:text'
;; or `:view' for `override', `:view' for companions).  Multiple keys coexist
;; cleanly on the same Host: decorations compose additively, companions order
;; by priority and overrides stack by priority.  Return non-nil when HOST-ID
;; was live and updated, or nil when absent.  Forbidden during rendering.
;;
;; Function: etaf-runtime-set-host-presentations (runtime key updates)
;;;###autoload (autoload 'etaf-runtime-set-host-presentations "lisp/etaf-presentation" nil nil)
;; Apply a list of `(HOST-ID . SPEC)' presentation UPDATES owned by KEY in
;; mounted RUNTIME in one atomic Ebox flush without firing
;; `etaf-runtime-after-commit-functions'.  Multiple keys coexist on the same
;; Host.  Unknown or unmounted HOST-IDs are skipped.  Return the number of
;; Hosts updated.  Invalid arguments signal `etaf-runtime-error'.  Forbidden
;; during rendering.
;;
;; Function: etaf-runtime-clear-presentations (runtime &optional key)
;;;###autoload (autoload 'etaf-runtime-clear-presentations "lisp/etaf-presentation" nil nil)
;; Remove attached presentations in mounted RUNTIME in one Ebox flush.  When
;; KEY is non-nil, clear only entries owned by KEY while keeping other owners
;; intact; otherwise clear all and restore every Host.  Return the number of
;; Hosts updated.  Forbidden during rendering.
;;
;; Function: etaf-runtime-list ()
;;;###autoload (autoload 'etaf-runtime-list "lisp/etaf-inspect" nil nil)
;; Return a list of all currently mounted live ETAF Runtimes ordered by mount
;; identity.
;;
;; Function: etaf-runtime-inspect-tree (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-inspect-tree "lisp/etaf-inspect" nil nil)
;; Return mounted RUNTIME's unified Component and Host tree as read-only data.
;; RUNTIME defaults to the active or current-buffer Runtime.  Each node carries
;; `:kind' (`component' or `host'), `:id', metadata and `:children'; transient
;; surfaces and presentation companions are excluded.  An unmounted Runtime
;; signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-host-id-at (runtime &optional position)
;;;###autoload (autoload 'etaf-runtime-host-id-at "lisp/etaf-inspect" nil nil)
;; Return `(INNERMOST-HOST-ID ... ROOT-HOST-ID)' at POSITION in mounted RUNTIME,
;; or nil when no Host covers POSITION (default point).  Presentation companion
;; nodes resolve to their owning application Host.  An unmounted Runtime signals
;; `etaf-runtime-error'.
;;
;; Function: etaf-runtime-inspect-host (runtime host-id)
;;;###autoload (autoload 'etaf-runtime-inspect-host "lisp/etaf-inspect" nil nil)
;; Return detailed read-only inspection snapshot for integer HOST-ID in mounted
;; RUNTIME, or nil when absent.  Computes box metrics, on-demand ECSS cascade
;; provenance and exact painted row spans without mutating buffers or caches.
;; Invalid arguments or an unmounted Runtime signal `etaf-runtime-error'.
;;
;; Function: etaf-runtime-inspect-component (runtime instance-id)
;;;###autoload (autoload 'etaf-runtime-inspect-component "lisp/etaf-inspect" nil nil)
;; Return detailed read-only snapshot for integer Component INSTANCE-ID in
;; mounted RUNTIME, or nil when absent.  Includes props, named bindings with
;; reactive metadata, Context bindings, local refs and render count.  Invalid
;; arguments or an unmounted Runtime signal `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-component-binding (runtime instance-id binding-name new-value)
;;;###autoload (autoload 'etaf-runtime-set-component-binding "lisp/etaf-inspect" nil nil)
;; Write NEW-VALUE to writable `etaf-ref' BINDING-NAME of Component INSTANCE-ID
;; in mounted RUNTIME and return t.  Signals `etaf-runtime-error' when RUNTIME
;; is unmounted, INSTANCE-ID or BINDING-NAME is unknown, or the binding is not a
;; writable `etaf-ref'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-inspect-focus (runtime)
;;;###autoload (autoload 'etaf-runtime-inspect-focus "lisp/etaf-inspect" nil nil)
;; Return detached focus, region and effective key-scope diagnostics for mounted
;; RUNTIME.  An unmounted Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-commit-summary (runtime)
;;;###autoload (autoload 'etaf-runtime-commit-summary "lisp/etaf-inspect" nil nil)
;; Return a lightweight summary plist of mounted RUNTIME's latest commit with
;; `:rev', `:new-instances', `:updated-instances', `:retired-instances' and
;; `:update-report'.  An unmounted Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-instances (x)
;;;###autoload (autoload 'etaf-runtime-instances "lisp/etaf-txn" nil nil)
;; Access slot "instances" of `etaf-runtime' struct X.
;;
;;
;; Function: etaf-runtime-mounted-p (x)
;;;###autoload (autoload 'etaf-runtime-mounted-p "lisp/etaf-txn" nil nil)
;; Access slot "mounted-p" of `etaf-runtime' struct X.
;;
;;
;; Function: etaf-runtime-refit (runtime viewport-width &optional viewport-height)
;;;###autoload (autoload 'etaf-runtime-refit "lisp/etaf-runtime" nil nil)
;; Refit mounted RUNTIME to VIEWPORT-WIDTH pixels and VIEWPORT-HEIGHT lines.
;; A fixed dimension replaces window-size tracking for that dimension; a nil
;; dimension follows the displaying window, so an application that needs a
;; custom line count keeps an adaptive width with `(etaf-runtime-refit RUNTIME
;; nil LINES)'.  Viewport units and viewport-dependent layout are re-resolved
;; and the changed region rewritten.
;; Return non-nil when the layout changed.  The refit is one Runtime operation:
;; a mount `:observer' and `etaf-performance-mode' receive it as kind `refit'
;; with its Ebox flush report.  A native input session does not delay the
;; refit; it applies immediately like any other refit.  A non-mounted Runtime
;; signals `etaf-runtime-error' and non-positive sizes signal
;; `wrong-type-argument'.
;;
;; Function: etaf-runtime-viewport (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-viewport "lisp/etaf-runtime" nil nil)
;; Return mounted RUNTIME's canvas viewport as (WIDTH . HEIGHT).
;; WIDTH is pixels and HEIGHT is lines; the value matches the renderer's
;; display-safe window size and follows `etaf-runtime-refit', including the
;; automatic refit after a window size change.  RUNTIME defaults to the Runtime
;; in the current buffer, and a non-mounted Runtime signals
;; `etaf-runtime-error'.  The read is reactive: a render, computed or effect
;; that reads it reruns after the viewport changes, so a Component can size
;; fixed-grid content such as images and video to the window.
;;
;; Function: etaf-image-kitty-available-p (&optional frame)
;;;###autoload (autoload 'etaf-image-kitty-available-p "lisp/etaf-runtime" nil nil)
;; Return a capability plist (:cell-width :cell-height :local) when FRAME
;; supports Kitty terminal graphics, or nil otherwise.  Applications sizing
;; `image' Hosts on compliant text terminals use `:cell-width' and
;; `:cell-height' to preserve aspect ratio without depending on Ebox directly.
;;
;; Function: etaf-image-kitty-stream-create (columns rows &optional frame)
;;;###autoload (autoload 'etaf-image-kitty-stream-create "lisp/etaf-runtime" nil nil)
;; Create a Kitty virtual placement stream for COLUMNS by ROWS cells on FRAME,
;; returning an opaque stream handle or nil when Kitty terminal graphics are
;; unavailable.
;;
;; Function: etaf-image-kitty-stream-grid (stream)
;;;###autoload (autoload 'etaf-image-kitty-stream-grid "lisp/etaf-runtime" nil nil)
;; Return an owned Unicode placeholder grid string for Kitty STREAM.
;;
;; Function: etaf-image-kitty-stream-present (stream bytes width height &optional format)
;;;###autoload (autoload 'etaf-image-kitty-stream-present "lisp/etaf-runtime" nil nil)
;; Present one frame of BYTES (WIDTH by HEIGHT, optional FORMAT `rgb24',
;; `rgba32', `png', or file-backed `rgb24-file', `rgba32-file', `png-file')
;; into Kitty STREAM in place without modifying Emacs buffers.
;;
;; Function: etaf-image-kitty-stream-destroy (stream)
;;;###autoload (autoload 'etaf-image-kitty-stream-destroy "lisp/etaf-runtime" nil nil)
;; Destroy Kitty STREAM and release its image resources on its terminal.
;;
;; Function: etaf-display-capabilities (&optional frame-or-runtime)
;;;###autoload (autoload 'etaf-display-capabilities "lisp/etaf-runtime" nil nil)
;; Return unified display capability facts for FRAME-OR-RUNTIME as a fresh
;; plist (`:tier', `:graphic', `:gpu', `:kitty', `:pixels', `:pixel-stream',
;; `:svg', `:child-frame', `:cell-width', `:cell-height', `:ascent',
;; `:density', `:local').  Reactive to display changes when read for a mounted
;; Runtime, and usable outside a Runtime by falling back to the selected frame.
;;
;; Function: etaf-display-metrics (&optional runtime)
;;;###autoload (autoload 'etaf-display-metrics "lisp/etaf-runtime" nil nil)
;; Return a fresh plist with RUNTIME's effective default-face :char-width,
;; :line-height (positive pixels) and :ascent (image baseline percentage).
;; RUNTIME defaults to the current Component or buffer Runtime; an unmounted
;; Runtime signals `etaf-runtime-error'.  Text displays use unit cells and
;; 100 percent ascent.  The read is reactive: a render, effect or computed
;; reruns after settled buffer text scaling even when the viewport is fixed.
;; Image producers can repartition native pixel content into aligned rows
;; without resetting application state.
;;
;; Function: etaf-runtime-window-viewport (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-window-viewport "lisp/etaf-runtime" nil nil)
;; Return RUNTIME's display-window viewport as (WIDTH . HEIGHT).
;; WIDTH is the width the window offers to a mounted tree: pixels on a
;; graphical frame, character cells on a text terminal.  HEIGHT is its body
;; height in lines.  Nil when no window displays RUNTIME's buffer; read
;; `etaf-runtime-viewport' for the canvas size instead.  A non-mounted Runtime
;; signals `etaf-runtime-error'.
;;
;; Function: etaf-scope-run (scope function)
;;;###autoload (autoload 'etaf-scope-run "etaf" nil nil)
;; Run FUNCTION with SCOPE active and return its value.  Effects, computeds,
;; watchers, child Scopes and cleanups created by FUNCTION belong to SCOPE.
;; An inactive SCOPE signals `etaf-reactive-error'.
;;
;; Function: etaf-scope-stop (scope)
;;;###autoload (autoload 'etaf-scope-stop "etaf" nil nil)
;; Dispose SCOPE and return cleanup conditions collected during teardown.
;; Stop child Scopes and owned effects, then run registered cleanup functions.
;; Errors and quits from cleanup are returned as condition data, not re-signaled;
;; remaining cleanup still runs. Stopping an already stopped Scope returns nil.
;; After stopping, SCOPE cannot be entered or accept effects or cleanup.
;; Call outside rendering; Component-owned Scopes are stopped automatically.
;;
;; Function: etaf-on-scope-dispose (function)
;;;###autoload (autoload 'etaf-on-scope-dispose "etaf" nil nil)
;; Register zero-argument FUNCTION for the current active Scope's disposal.
;; Return FUNCTION. Cleanup runs once, in reverse registration order, after
;; child Scopes and effects stop. A missing or stopped Scope signals an error.
;; Cleanup errors are collected by `etaf-scope-stop` without aborting teardown.
;;
;; Function: etaf-scoped-timer (delay repeat function &rest args)
;;;###autoload (autoload 'etaf-scoped-timer "etaf" nil nil)
;; Create a timer via `run-at-time' and bind its cancellation to the active
;; Effect Scope when `(etaf-current-effect-scope)' is non-nil.  Returns the
;; timer object.
;;
;; Function: etaf-scoped-hook (hook function &optional depth local-buffer)
;;;###autoload (autoload 'etaf-scoped-hook "etaf" nil nil)
;; Add FUNCTION to HOOK (globally, or buffer-locally in LOCAL-BUFFER when
;; non-nil, checking `buffer-live-p' on teardown) and register automatic
;; `remove-hook' on the active Effect Scope.  Returns a removal closure.
;;
;; Function: etaf-set-value (source new-value)
;;;###autoload (autoload 'etaf-set-value "etaf" nil nil)
;; Set writable reactive SOURCE to NEW-VALUE and return NEW-VALUE.
;;
;; Function: etaf-state ()
;;;###autoload (autoload 'etaf-state "etaf" nil nil)
;; Return the current Component instance's exact setup result.
;; The accessor is valid only while rendering a Component that declares setup.
;; A defined setup may return nil; setup presence is tracked independently.
;; Prefer named `:bindings' for handles used by the View and event callbacks.
;; Components using named bindings cannot also use this accessor.
;;
;; Function: etaf-surface-provide (surface)
;;;###autoload (autoload 'etaf-surface-provide "etaf" nil nil)
;; Provide SURFACE (`etaf-surface-create') to the current Component subtree.
;;
;; A host that frames content provides the slot, and the content declares its
;; own Theme, mode cell and mode labels on it with `etaf-surface-declare'.
;; The host reads the result after mounting; content outside such a host gets
;; nil from `etaf-surface-host' and keeps painting itself.
;;
;; Function: etaf-surface-host ()
;;;###autoload (autoload 'etaf-surface-host "etaf" nil nil)
;; Return the surface declaration of the nearest host, or nil.
;;
;; Call it from a Component `:setup' and declare only when it is non-nil, so
;; the same View works in a floating panel and in an ordinary buffer.
;;
;; Function: etaf-surface-create ()
;;;###autoload (autoload 'etaf-surface-create "etaf" nil nil)
;; Return an empty surface declaration for a host to provide.
;; The host provides it with `etaf-surface-provide' before rendering the
;; content and reads `etaf-surface-theme', `etaf-surface-mode' and
;; `etaf-surface-modes' afterwards.
;;
;; Function: etaf-surface-declare (surface &key theme mode modes)
;;;###autoload (autoload 'etaf-surface-declare "etaf" nil nil)
;; Declare the content's own surface on host SURFACE.
;;
;; THEME is a ref or computed holding the Theme plist the content paints
;; with, MODE a ref holding its current mode symbol, and MODES the ordered
;; alist of (MODE . LABEL) it can switch between.  A host paints its frame,
;; title bar and border from THEME and offers MODES as its switch, so the
;; content's palette and its switch stay one state: the host writes MODE, the
;; content reads it, and a change on either side repaints both.  Only the
;; keywords given are replaced.  An invalid value, or calling it while
;; rendering, signals an error before anything is stored.
;;
;; Function: etaf-surface-theme (surface)
;;;###autoload (autoload 'etaf-surface-theme "etaf" nil nil)
;; Return SURFACE's Theme source (a ref or computed), or nil.
;;
;; Function: etaf-surface-mode (surface)
;;;###autoload (autoload 'etaf-surface-mode "etaf" nil nil)
;; Return SURFACE's mode ref, or nil.  A host writes it to switch the content,
;; and the content's own switch writes the same ref.
;;
;; Function: etaf-surface-modes (surface)
;;;###autoload (autoload 'etaf-surface-modes "etaf" nil nil)
;; Return SURFACE's ordered alist of (MODE . LABEL), or nil.
;;
;; Function: etaf-string-pixel-width (string)
;;;###autoload (autoload 'etaf-string-pixel-width "lisp/etaf-measure" nil nil)
;; Return the display pixel width of STRING's first line.
;; The measure honors STRING's `face' and `display' properties, so styled text
;; and plain text can measure differently.  A newline ends the measurement and
;; an empty string is zero.  A non-string signals `wrong-type-argument'.
;;
;; Function: etaf-theme-current-mode ()
;;;###autoload (autoload 'etaf-theme-current-mode "etaf" nil nil)
;; Return the current frame color mode as `light' or `dark'.
;;
;; This is only the default mode for palette resolution.  An application-owned
;; Theme toggle should pass its explicit mode to `etaf-theme-resolve-palette'
;; instead of changing the Emacs frame.  The function also ties its caller to
;; the theme-switch signal: a Theme computed that reads this value re-derives
;; once after an Emacs theme switch instead of keeping the mode it first read.
;;
;; Function: etaf-theme-provide (theme)
;;;###autoload (autoload 'etaf-theme-provide "etaf" nil nil)
;; Provide THEME property defaults to the current Component subtree.
;;
;; THEME is a property plist such as `(:color "#F4F6FB" :bgcolor "#202634")'.
;; Defaults enter Ebox as UA-origin declarations and follow ECSS precedence,
;; including UA-important precedence over author-important values. Normal Host
;; and Component declarations override normal defaults. Reactive ref/computed
;; plists remain tracked; invalid resolved values signal before the buffer is
;; written.
;;
;; Function: etaf-theme-resolve-palette (palette mode)
;;;###autoload (autoload 'etaf-theme-resolve-palette "etaf" nil nil)
;; Resolve semantic PALETTE token specs for explicit MODE.
;;
;; PALETTE is a keyword plist.  Each value may be a color string, a
;; `(LIGHT . DARK)' pair, or a `(:light LIGHT :dark DARK)' plist.  MODE is
;; `light' or `dark'.  The result is an ordinary Theme plist suitable for
;; `etaf-theme-provide'.  ETAF owns this semantic contract; a renderer-specific
;; palette package may adapt its own registry into this shape at the boundary.
;;
;; Function: etaf-theme-token (key &optional default transform)
;;;###autoload (autoload 'etaf-theme-token "etaf" nil nil)
;; Return a deferred Theme token for a static Component style.
;;
;; KEY is resolved when ETAF lowers the Component's `:styles' declaration, so a
;; static rule can use the current inherited Theme without turning every retained
;; Host into an inline dynamic property.  DEFAULT is used when KEY is absent.
;; TRANSFORM, when non-nil, is a pure function applied after nested defaults have
;; resolved; it lets a semantic color token lower to a backend value such as a
;; border specification without reading Theme during Component render.
;; The returned list is intentionally data, which also makes it safe to place
;; directly in a quoted `((SELECTOR PROPERTY VALUE ...) ...)' form.
;;
;; Function: etaf-theme-token-p (value)
;;;###autoload (autoload 'etaf-theme-token-p "etaf" nil nil)
;; Return non-nil when VALUE is a deferred ETAF Theme token.
;;
;; Function: etaf-toggleable (&rest attributes)
;;;###autoload (autoload 'etaf-toggleable "lisp/etaf-behavior" nil nil)
;; Return a Behavior converting ATTRIBUTES into a toggleable press action.
;;
;; `:value' and `:on-change' configure the action; all other attributes remain
;; part of the returned Behavior.
;;
;; Function: etaf-draggable-controlled (read on-change &key axis delta on-start on-move on-end on-cancel)
;;;###autoload (autoload 'etaf-draggable-controlled "lisp/etaf-controlled-behavior" nil nil)
;; Return a controlled drag Behavior for aggregate geometry state.  READ returns
;; a plist with :x/:y facts; ON-CHANGE receives the next detached plist.  AXIS
;; selects x, y or both.  DELTA converts Ebox pixel movement to caller units.
;; The Behavior retains only a transient gesture origin.  Construct the
;; Behavior once in a retained `:bindings' owner (or another retained owner),
;; not inside `:render': a render-created closure is a new handler identity and
;; cannot carry an active gesture across a parent projection.
;;
;; Function: etaf-resizable-controlled (read on-change &key edges min-width max-width min-height max-height delta on-start on-resize on-end on-cancel)
;;;###autoload (autoload 'etaf-resizable-controlled "lisp/etaf-controlled-behavior" nil nil)
;; Return a controlled resize Behavior for aggregate :x/:y/:width/:height
;; state.  EDGES defaults to right and bottom; READ supplies the current
;; numeric geometry and ON-CHANGE receives the next detached geometry plist.
;; Bounds and DELTA conversion are applied before the callback.  The Behavior
;; does not retain persistent application geometry.  Construct it once in a
;; retained `:bindings' owner when a parent may render during a gesture; a
;; render-created closure intentionally starts a fresh Behavior lifecycle.
;;
;; Function: etaf-draggable (&key x y axis delta on-start on-move on-end on-cancel)
;;;###autoload (autoload 'etaf-draggable "lisp/etaf-behavior" nil nil)
;; Return a Behavior that moves caller-owned numeric coordinate refs from Ebox
;; drag deltas.  X and Y must be writable `etaf-ref' values for the selected
;; AXIS (nil infers x, y, or both).  Each move and end writes the refs through
;; the normal reactive boundary; Ebox retains the gesture target and ETAF owns
;; no window or pointer state.  Optional callbacks receive the source gesture;
;; move/end run after writes and cancel leaves the last accepted values.
;; The Behavior also binds M-<arrow> keys (Move left/right/up/down along AXIS)
;; through `etaf-drag-step' so the Host moves one cell per key press;
;; `etaf-draggable-controlled' binds the same keys.
;;
;; Function: etaf-resizable (&key x y width height edges min-width max-width min-height max-height delta on-start on-resize on-end on-cancel)
;;;###autoload (autoload 'etaf-resizable "lisp/etaf-behavior" nil nil)
;; Return a Behavior that resizes caller-owned numeric geometry refs from Ebox
;; drag deltas.  EDGES defaults to right and bottom; left/top also update X/Y
;; so the opposite edge stays fixed.  WIDTH/HEIGHT and required coordinate refs
;; must be writable `etaf-ref' values.  Numeric min/max bounds clamp candidates
;; before publication.  Optional callbacks receive the source gesture and
;; resize/end run after refs are updated.  This Behavior has no desktop-window
;; policy and does not call Ebox private APIs.
;; It binds M-S-<arrow> keys (Wider, Narrower, Taller, Shorter) that grow or
;; shrink the dragged EDGES by one cell; `etaf-resizable-controlled' binds
;; the same keys.  Put move and resize Behaviors on separate Hosts, since one Host's
;; :on-drag handlers all receive every gesture.
;;
;; Function: etaf-transient-space-borrowed-p (window committed-rows)
;;;###autoload (autoload 'etaf-transient-space-borrowed-p "lisp/etaf-runtime" nil nil)
;; Return non-nil when transient UI borrows lines from WINDOW.
;; COMMITTED-ROWS is the body height WINDOW's caller last laid out for.  The
;; minibuffer and the echo area keep one body line at rest; while one of them
;; is taller (an active completion session, a wrapped prompt or message) its
;; extra lines are borrowed from the display windows.  While they are and
;; WINDOW is shorter than COMMITTED-ROWS, a caller that laid out for
;; COMMITTED-ROWS keeps that layout instead of recomputing one for the borrowed
;; height.  Growth, a nil commitment and a shorter window with no transient UI
;; are real geometry, so they return nil and the caller follows the window.
;;
;; Use this in a `window-size-change-functions' handler that fits application
;; layout state to its window, so a completion popup or prompt does not shrink
;; the application; the framework's own canvas already keeps its committed
;; viewport for the same borrow.
;;
;; Function: etaf-unmount (&optional runtime)
;;;###autoload (autoload 'etaf-unmount "lisp/etaf-runtime" nil nil)
;; Unmount RUNTIME, defaulting to the active or `current-buffer' Runtime.
;;
;; Function: etaf-value (source)
;;;###autoload (autoload 'etaf-value "etaf" nil nil)
;; Read reactive SOURCE and track the read in the current effect.
;;
;; Function: etaf-update-value (source function &rest arguments)
;;;###autoload (autoload 'etaf-update-value "etaf" nil nil)
;; Replace writable ref SOURCE with FUNCTION applied to its current value and
;; ARGUMENTS, returning the replacement.  For example:
;; (etaf-update-value count #'+ 2).  FUNCTION runs once; it must return a new
;; value without mutating the old value or performing external effects.
;; Rendering and read-only sources are rejected before FUNCTION runs.  An
;; updater error leaves the ref unchanged.  A later publication error retains
;; the application write, as with `etaf-set-value'.  Existing shallow equality,
;; reactive tracking and event batching apply; there is no implicit deep copy.
;;
;; Function: etaf-host-ref-row-spans (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-row-spans "lisp/etaf-host-bridge" nil nil)
;; Return the committed Ebox `(ROW BEG END)' row spans of HOST-REF in mounted
;; RUNTIME, or nil when HOST-REF is absent or not laid out.
;;
;; Function: etaf-host-ref-geometry (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-geometry "lisp/etaf-host-bridge" nil nil)
;; Return the committed layout geometry plist (`:x', `:y', `:width', `:height')
;; of HOST-REF in mounted RUNTIME, or nil when absent or not laid out.
;;
;; Function: etaf-host-surface-rect (runtime ref &optional window)
;;;###autoload (autoload 'etaf-host-surface-rect "lisp/etaf-viewport" nil nil)
;; Return unified frame-relative surface geometry plist for Host REF across
;; both text-buffer and GPU mounts: `(:frame F :window W :buffer B :x X :y Y
;; :width W :height H :clip (CX CY CW CH) :visible BOOL :occluded BOOL)', or
;; nil when RUNTIME or REF is not live.
;;
;; Function: etaf-runtime-overlay-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-overlay-active-p "lisp/etaf-host-bridge" nil nil)
;; Return non-nil when RUNTIME (default current mounted Runtime) has an active
;; root surface or named root overlay.
;;
;; Hook: etaf-overlay-sync-functions
;; Abnormal hook run with no arguments after fullscreen or floating viewport
;; transitions so external native overlay layers (such as `etaf-media') can
;; resynchronize without coupling into `etaf'.
;;
;; Macro: etaf-view (form &optional _environment)
;;;###autoload (autoload 'etaf-view "etaf" nil nil 'macro)
;; Construct a normalized ETAF View from structural FORM.
;;
;; FORM uses one grammar for Hosts and Component calls:
;;
;;   (NAME :PROPERTY VALUE ... CHILD ...)
;;
;; Properties must come first and children must come last.  Property values are
;; ordinary Elisp expressions.  In structural child positions, `(expr FORM)'
;; returns nil, strings, typed Views, or proper sequences of those values.
;; Inside a `text' Host, an expression must return one string.
;;
;; The core Hosts are `text', `box', `row', `column', `flex', `grid' and
;; `image'.  `image' renders one local media source as a fixed cell grid and
;; takes :src (a file path, or an image descriptor such as `create-image'
;; returns with :type and :data or :file, for in-memory thumbnails and
;; generated SVG), :columns and :rows (positive integers) plus an optional
;; :adapter (`auto', `kitty', `text' or `placeholder').  The source is scaled to fill
;; the grid exactly; callers preserve aspect ratios by choosing the grid.
;; :inset (TOP . BOTTOM), pixels under one line height, leaves a graphics
;; image that much empty space inside its first and last rows, showing the
;; surrounding background, for a sub-line gap from adjacent text.
;; Unreadable or
;; undecodable sources become a placeholder instead of failing the render, and
;; the image owns its size, clipping and wrapping; wrap it in ordinary Boxes
;; for spacing, paint and interaction.
;;
;; Error: etaf-view-error
;; Invalid ETAF View
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Error: etaf-view-syntax-error
;; Invalid ETAF View syntax
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-canvas-cell (&optional runtime)
;;;###autoload (autoload 'etaf-canvas-cell "lisp/etaf-viewport" nil nil)
;; Return the cell the canvas draws as (CHAR-WIDTH . LINE-HEIGHT) pixels.
;; A canvas resolves `ch' and `lh' with this cell, so a layout that turns
;; pixels into cells divides by it rather than by the frame's face.
;;
;; Function: etaf-canvas-columns (&optional runtime)
;;;###autoload (autoload 'etaf-canvas-columns "lisp/etaf-viewport" nil nil)
;; Return how many whole cells wide RUNTIME's canvas viewport is.
;; A reactive read: a render that fits its layout this way reruns when the
;; viewport or the cell changes.
;;
;; Function: etaf-fit-columns (available preferred minimum &optional gap)
;;;###autoload (autoload 'etaf-fit-columns "lisp/etaf-viewport" nil nil)
;; Return (:across N :item W :offset O) fitting AVAILABLE canvas cells.
;; Items want PREFERRED cells and keep at least MINIMUM, GAP defaults to 3;
;; a column is added only while every item keeps its minimum, and OFFSET is
;; the cells to leave on one side so the remainder is symmetric.
;;
;; Function: etaf-viewport ()
;;;###autoload (autoload 'etaf-viewport "lisp/etaf-viewport" nil nil)
;; Return the viewport of the current Component subtree as (PIXELS . ROWS).
;; PIXELS is the width in pixels and ROWS the height in lines.  Inside an
;; `etaf-viewport-region' the value is that region's committed size; elsewhere
;; it is the mounted Runtime's viewport (see `etaf-runtime-viewport').  A
;; region reads as nil until its first flush commits geometry.
;;
;; The value is reactive: a render, effect or computed that reads it runs
;; again after the region or Runtime viewport changes.  Wrap application
;; content in `etaf-viewport-region' to make one application lay out for
;; whatever region hosts it instead of the whole mount.
;;
;; Component: etaf-viewport-region ()
;; Wrap its content in a nested viewport region.
;;
;; The region fills the space its parent gives it and publishes its committed
;; box as the viewport of every Component below it (see `etaf-viewport').
;; Application content wrapped in it lays out for the region instead of the
;; whole mount.  Host attributes passed at the call site (`:class', `:width',
;; `:height' and the other Host attributes) override the region's own
;; defaults.
;;
;; Do not give a region padding or a border: its border box is the published
;; viewport, so inset the content inside the region instead.
;;
;; Function: etaf-selector (source &key (test 'equal) name)
;;;###autoload (autoload 'etaf-selector "etaf" nil nil)
;; Return a function of KEY that is non-nil while reactive SOURCE equals KEY.
;; TEST is a hash table test (eq, eql or equal).  A reader depends only on its
;; own KEY, so moving a selection across a long list notifies the two affected
;; rows instead of every row.  Create it during Component setup or bindings;
;; the Scope owns its watcher.  Read it inside the View property or render it
;; updates, for example :background-color (if (funcall selected id) ...).
;;
;; Macro: etaf-untracked (&rest body)
;;;###autoload (autoload 'etaf-untracked "etaf" nil nil 'macro)
;; Evaluate BODY without collecting reactive dependencies on the active observer.
;;
;; Function: etaf-keymap-define-entries (map name group parent entries)
;;;###autoload (autoload 'etaf-keymap-define-entries "lisp/etaf-keys-core" nil nil)
;; Populate sparse keymap MAP in place with ENTRIES and record help metadata
;; under NAME and GROUP, optionally inheriting from PARENT.
;;
;; Function: etaf-watch (source callback &key immediate (flush 'pre) test name)
;;;###autoload (autoload 'etaf-watch "etaf" nil nil)
;; Watch SOURCE and call CALLBACK with NEW and OLD values.
;;
;; SOURCE is a ref, computed or zero-argument function.  IMMEDIATE calls
;; CALLBACK for the initial value.  FLUSH is `pre' (before mounted Runtimes
;; write their buffers) or `post' (after).  TEST and NAME customize comparison
;; and diagnostics.  When CALLBACK returns a function, it runs before the next
;; callback and when the watcher stops.  Return a zero-argument stop function.
;; A watcher created during Component setup runs its callback in that
;; Component's environment on every later run, so Context and Runtime reads
;; inside the callback keep working after the first run.
;;
;; Function: etaf-watch-effect (function &key (flush 'pre) name)
;;;###autoload (autoload 'etaf-watch-effect "etaf" nil nil)
;; Run FUNCTION immediately and again after a reactive dependency change.
;;
;; FLUSH is `pre' or `post' as in `etaf-watch'.  NAME optionally labels the
;; effect.  If FUNCTION returns a function, it cleans up the previous run and
;; runs when the effect stops.  Return a zero-argument stop function.
;; An effect created during Component setup runs in that Component's
;; environment on every later run, so Context and Runtime reads inside it keep
;; working after the first run.
;;

;; Function: etaf-start-transition (function &key pending on-complete)
;;;###autoload (autoload 'etaf-start-transition "etaf" nil nil)
;; Schedule non-urgent state update FUNCTION on the next event-loop turn inside
;; one reactive batch.  Tracks pending status through `etaf-transition-pending-p'
;; and optional writable ref PENDING, runs optional ON-COMPLETE after settling,
;; and returns a zero-argument cancel function.
;;
;; Function: etaf-transition-pending-p ()
;;;###autoload (autoload 'etaf-transition-pending-p "etaf" nil nil)
;; Reactive reader returning non-nil while any `etaf-start-transition' is pending.
;;
;; Function: etaf-portal-register-host (target host-function)
;;;###autoload (autoload 'etaf-portal-register-host "lisp/etaf-portal" nil nil)
;; Register HOST-FUNCTION as the Portal adapter for symbol TARGET (`child-frame',
;; etc.), or unregister when HOST-FUNCTION is nil.
;;
;; Function: etaf-portal-host (target)
;;;###autoload (autoload 'etaf-portal-host "lisp/etaf-portal" nil nil)
;; Return the registered Portal host adapter for symbol TARGET, or nil.
;;
;; Component: etaf-portal (&key (target 'in-buffer) (open t) name title width height max-height (z-index 1000) backdrop on-close header-format)
;; Project default slot children into TARGET (`in-buffer', `child-frame',
;; `header-line', or a registered host target) while OPEN is non-nil.
;; `in-buffer' mounts into the owning Runtime's root overlay layer; `child-frame'
;; delegates to the registered host (falling back to `in-buffer' when unavailable);
;; `header-line' projects into buffer-local `header-line-format' and restores it
;; on close or unmount.
;;
;; Function: etaf-render-phase-p ()
;;;###autoload (autoload 'etaf-render-phase-p "etaf" nil nil)
;; Return non-nil while an ETAF View render pass is active.
;;
;; Function: etaf-reactive-tracking-p ()
;;;###autoload (autoload 'etaf-reactive-tracking-p "etaf" nil nil)
;; Return non-nil while a reactive computed or effect is tracking reads.
;;
;; Function: etaf-assert-not-rendering (operation)
;;;###autoload (autoload 'etaf-assert-not-rendering "etaf" nil nil)
;; Signal `etaf-render-side-effect-error' for OPERATION during a render pass.
;;
;; Function: etaf-lazy-ref (initial-value &key test name)
;;;###autoload (autoload 'etaf-lazy-ref "etaf" nil nil)
;; Create a writable shallow ref without checking the render-phase guard.
;; Intended for keyed stores and selection tables that allocate per-key cells
;; lazily on first read during View rendering.
;;
;; Function: etaf-current-effect-scope ()
;;;###autoload (autoload 'etaf-current-effect-scope "etaf" nil nil)
;; Return the currently active Effect Scope, or nil outside scoped execution.
;;
;; Macro: etaf-observer-with-stage ((provider stage &rest metadata) &rest body)
;;;###autoload (autoload 'etaf-observer-with-stage "lisp/etaf-observer" nil nil 'macro)
;; Execute BODY as an observed PROVIDER STAGE with optional METADATA plist.
;; Zero-overhead direct execution when no Runtime observer is active.
;;
;; Function: etaf-theme-value (key &optional default)
;;;###autoload (autoload 'etaf-theme-value "etaf" nil nil)
;; Return Theme property KEY from inherited defaults, or DEFAULT.
;;
;; Function: etaf-runtime-ext-get (runtime key)
;;;###autoload (autoload 'etaf-runtime-ext-get "lisp/etaf-txn" nil nil)
;; Return the extension value stored under symbol KEY on RUNTIME, or nil.
;;
;; Function: etaf-runtime-ext-put (runtime key value)
;;;###autoload (autoload 'etaf-runtime-ext-put "lisp/etaf-txn" nil nil)
;; Store extension VALUE under symbol KEY on RUNTIME and return VALUE.
;;
;; Function: etaf-runtime-ext-rem (runtime key)
;;;###autoload (autoload 'etaf-runtime-ext-rem "lisp/etaf-txn" nil nil)
;; Remove extension entry KEY from RUNTIME and return nil.
;;
;; Function: etaf-register-renderer (name driver)
;;;###autoload (autoload 'etaf-register-renderer "lisp/etaf-runtime" nil nil)
;; Register or unregister renderer DRIVER plist under symbol NAME.
;; DRIVER keys: `:available-p', `:auto-p', `:init', `:commit', `:flush',
;; `:unmount'.  Pass nil DRIVER to unregister.
;;
;; Function: etaf-renderer (name)
;;;###autoload (autoload 'etaf-renderer "lisp/etaf-runtime" nil nil)
;; Return the registered renderer driver plist for symbol NAME, or nil.
;;
;; Function: etaf-runtime-set-header-line (runtime owner priority format)
;;;###autoload (autoload 'etaf-runtime-set-header-line "lisp/etaf-runtime" nil nil)
;; Claim RUNTIME's `header-line-format' for symbol OWNER at integer PRIORITY.
;; Higher priority wins (`sticky' = 10, `portal' = 50, `pip' = 90).  Restores
;; lower layers or the original buffer `header-line-format' when released.
;;
;; Function: etaf-runtime-clear-header-line (runtime owner)
;;;###autoload (autoload 'etaf-runtime-clear-header-line "lisp/etaf-runtime" nil nil)
;; Release symbol OWNER's header-line claim on RUNTIME and restore lower layers.
;;
;; Function: etaf-runtime-require-mounted (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-require-mounted "lisp/etaf-txn" nil nil)
;; Return mounted RUNTIME, the active Runtime or the current buffer's Runtime.
;; Signals `etaf-runtime-error' when none is mounted.
;;
;; Function: etaf-runtime-host-node (runtime ref)
;;;###autoload (autoload 'etaf-runtime-host-node "lisp/etaf-host-bridge" nil nil)
;; Return the committed Ebox node of RUNTIME's Host REF, or nil.
;;
;; Function: etaf-runtime-node-host-ref (runtime node)
;;;###autoload (autoload 'etaf-runtime-node-host-ref "lisp/etaf-host-bridge" nil nil)
;; Return the reference of RUNTIME's nearest registered Host at or above NODE.
;;
;; Function: etaf-runtime-handler-for (runtime host-ref)
;;;###autoload (autoload 'etaf-runtime-handler-for "lisp/etaf-host-bridge" nil nil)
;; Return HOST-REF's event handlers in RUNTIME as ((KIND . FUNCTION) ...).
;;
;; Function: etaf-runtime-host-ancestor-refs (runtime host-ref)
;;;###autoload (autoload 'etaf-runtime-host-ancestor-refs "lisp/etaf-host-bridge" nil nil)
;; Return the semantic Host references above HOST-REF in RUNTIME, nearest first.
;;
;; Function: etaf-runtime-sorted-host-refs (runtime table)
;;;###autoload (autoload 'etaf-runtime-sorted-host-refs "lisp/etaf-host-bridge" nil nil)
;; Return committed Host refs from index hash TABLE in RUNTIME document order.
;;
;; Hook: etaf-keys-base-binding-functions
;; Abnormal hook run with `(MAP MODAL-P)' when rebuilding `etaf-base-map'.
;;
;; Variable: etaf-keys-pane-provider-function
;; Optional function `(RUNTIME)' returning pane scope plist `(:panes :all-panes :active-pane)'.
;;
;; Hook: etaf-keys-pane-focus-hook
;; Hook run with `(RUNTIME REF)' when keyboard focus moves to Host REF.
;;
;; Variable: etaf-keys-pane-cycle-function
;; Optional function `(RUNTIME DELTA)' cycling workspace panes on Tab/S-Tab.
;;
;; Hook: etaf-keys-modal-guard-functions
;; Abnormal hook `(RUNTIME BOUNDARY-P)' returning guard keymap(s) below modal keys.
;;
;; Hook: etaf-keys-dismiss-functions
;; Abnormal hook `(RUNTIME &optional QUERY-ONLY)' for dismissing extension layers.
;;
;; Variable: etaf-keys-help-active-function
;; Optional function `(RUNTIME)' returning non-nil while key help is active.
;;
;; Variable: etaf-keys-close-function
;; Optional zero-argument function invoked by fallback `q' when unbound.
;;
;; Hook: etaf-keys-reserved-event-functions
;; Abnormal hook returning extra reserved event vectors blocked from extension layers.
;;
;; Function: etaf-keys-rebuild-base-maps ()
;;;###autoload (autoload 'etaf-keys-rebuild-base-maps "lisp/etaf-keys" nil nil)
;; Rebuild `etaf-base-map' and refresh keymap stacks across mounted Runtimes.
;;
;; Function: etaf-keys-sync (runtime &optional force)
;;;###autoload (autoload 'etaf-keys-sync "lisp/etaf-keys" nil nil)
;; Synchronize mounted RUNTIME's composed keymap stack.
;;
;; Function: etaf-keys-bind-fallback (map key command)
;;;###autoload (autoload 'etaf-keys-bind-fallback "lisp/etaf-keys-workspace" nil nil)
;; Bind KEY in MAP to COMMAND only when no lower buffer map claims KEY.
;;
;; Function: etaf-keys-chain (runtime &optional from)
;;;###autoload (autoload 'etaf-keys-chain "lisp/etaf-events" nil nil)
;; Return RUNTIME's active Host ref chain from FROM (or focus/point) outward.
;;
;; Function: etaf-keys-boundary-p (runtime ref)
;;;###autoload (autoload 'etaf-keys-boundary-p "lisp/etaf-events" nil nil)
;; Return non-nil when Host REF is a `:focus-scope' boundary in RUNTIME.
;;
;; Function: etaf-keys-scope-root (runtime &optional from)
;;;###autoload (autoload 'etaf-keys-scope-root "lisp/etaf-events" nil nil)
;; Return the Ebox root node of RUNTIME's active keyboard scope from FROM.
;;
;; Function: etaf-keys-scope-stops (runtime)
;;;###autoload (autoload 'etaf-keys-scope-stops "lisp/etaf-events" nil nil)
;; Return engine-ordered Ebox focus stop nodes inside RUNTIME's active scope.
;;
;; Function: etaf-keys-dismiss-ref (runtime chain)
;;;###autoload (autoload 'etaf-keys-dismiss-ref "lisp/etaf-keys-core" nil nil)
;; Return the nearest enabled Host ref in CHAIN with `:on-dismiss' in RUNTIME.
;;
;; Function: etaf-keys-run (runtime ref command)
;;;###autoload (autoload 'etaf-keys-run "lisp/etaf-keys-core" nil nil)
;; Execute COMMAND for Host REF in mounted RUNTIME inside an event batch.
;;
;; Function: etaf-keys-scope-info (runtime)
;;;###autoload (autoload 'etaf-keys-scope-info "lisp/etaf-keys" nil nil)
;; Return RUNTIME's active composed keymap scope info plist.
;;
;; Function: etaf-keys-keymap-metadata (map &optional sym)
;;;###autoload (autoload 'etaf-keys-keymap-metadata "lisp/etaf-keys-core" nil nil)
;; Return recorded help metadata plist `(:name :group :entries)' for MAP or SYM.
;;
;; Function: etaf-keys-resolve-binding-key (runtime entry)
;;;###autoload (autoload 'etaf-keys-resolve-binding-key "lisp/etaf-keys-core" nil nil)
;; Resolve effective key string or vector for key ENTRY in RUNTIME, or nil.
;;
;; Function: etaf-keys-reserved-events ()
;;;###autoload (autoload 'etaf-keys-reserved-events "lisp/etaf-keys-core" nil nil)
;; Return event vectors reserved against extension key layers and input maps.
;;
;; Function: etaf-runtime-key-layers (runtime)
;;;###autoload (autoload 'etaf-runtime-key-layers "lisp/etaf-keys" nil nil)
;; Return registered extension key layers alist on RUNTIME.
;;
;; Function: etaf-runtime-active-keymap (runtime)
;;;###autoload (autoload 'etaf-runtime-active-keymap "lisp/etaf-keys" nil nil)
;; Return RUNTIME's currently composed active keymap, or nil.
;;
;; Hook: etaf-inspect-value-preview-functions
;; Abnormal hook `(VALUE)' returning a preview string for custom runtime types.
;;
;; Hook: etaf-inspect-binding-format-functions
;; Abnormal hook `(NAME VALUE)' returning an inspection plist for custom bindings.
;;
;; Variable: etaf-inspect-help-data-function
;; Function `(RUNTIME)' supplying keyboard help data for focus inspection
;; (defaults to `etaf-help-data'), or nil to omit help data.
;;
;;
;; --- Consolidated from etaf-anim ---
;; Function: etaf-transition (source &key (duration 0.2) (easing 'ease-out) (delay 0) name on-complete)
;;;###autoload (autoload 'etaf-transition "lisp/etaf-animation" nil nil)
;; Return a ref that follows reactive SOURCE over DURATION seconds.
;; SOURCE is a ref, computed or zero-argument function as in `etaf-watch'; the
;; returned ref starts at SOURCE's current value.  Every later SOURCE change
;; restarts the interpolation from the value currently shown, so interruption
;; never jumps.  DURATION of zero with zero DELAY applies the target at once.
;; DELAY waits that many seconds on the shared clock before interpolating.
;; EASING is a name from `etaf-animation-easings' or a function.  ON-COMPLETE
;; runs after a run reaches SOURCE.  Read the returned ref with `etaf-value'
;; wherever the display follows it.  Created during Component setup or
;; `:bindings', the animation belongs to its Scope and stops on disposal;
;; otherwise call `etaf-animation-stop'.  NAME labels diagnostics, and invalid
;; inputs signal `etaf-animation-error'.
;;
;; Function: etaf-spring (source &key stiffness damping mass (precision 0.01) preset name on-complete)
;;;###autoload (autoload 'etaf-spring "lisp/etaf-animation" nil nil)
;; Return a ref that follows reactive SOURCE with damped spring physics.
;; Unlike `etaf-transition', changing SOURCE mid-flight preserves the current
;; velocity so rapid retargeting carries natural momentum.  PRESET names a
;; bundle in `etaf-animation-spring-presets'; explicit STIFFNESS, DAMPING or
;; MASS override the preset (or defaults 180, 22, 1).  PRECISION is the
;; positive settling threshold.  Supports numbers, color strings and equal-shape
;; lists or vectors containing them.  Scope ownership, ON-COMPLETE and
;; `etaf-animation-error' validation follow `etaf-transition'.
;;
;; Function: etaf-animation-frames (frames &key (interval 0.1) (loop t) name on-complete)
;;;###autoload (autoload 'etaf-animation-frames "lisp/etaf-animation" nil nil)
;; Return a ref cycling through FRAMES every INTERVAL seconds.
;; FRAMES is a nonempty list or vector shown in order; LOOP nil stops on the
;; last frame and runs ON-COMPLETE.  Read the returned ref with `etaf-value'
;; wherever the display follows it.  Scope ownership and `etaf-animation-error'
;; validation follow `etaf-transition'.
;;
;; Function: etaf-animation-tick (callback &key (interval 0) name)
;;;###autoload (autoload 'etaf-animation-tick "lisp/etaf-animation" nil nil)
;; Subscribe CALLBACK (DT ELAPSED) to the shared clock and return an elapsed
;; ref.  INTERVAL is a nonnegative minimum spacing in animation seconds between
;; invocations; zero runs on every tick.  The returned ref holds elapsed
;; animation seconds and accepts `etaf-animation-stop', `etaf-animation-finish'
;; and `etaf-animation-active-p'.  Scope ownership follows `etaf-transition'.
;;
;; Function: etaf-animation-timeline (steps &key loop name on-complete)
;;;###autoload (autoload 'etaf-animation-timeline "lisp/etaf-animation" nil nil)
;; Run declarative STEPS on the shared clock and return its step-index ref.
;; STEPS is a nonempty list of step plists: `(:delay SECONDS)', `(:call FN)',
;; `(:run FN :duration SECONDS [:easing EASING])' and `(:parallel STEP-LIST)'.
;; LOOP non-nil repeats from the first step; otherwise ON-COMPLETE runs after
;; the final step.  `etaf-animation-finish' completes remaining steps in order
;; and runs ON-COMPLETE; when `etaf-animation-enabled' is nil, a non-looping
;; timeline resolves its steps immediately.  Scope ownership follows
;; `etaf-transition'.
;;
;; Function: etaf-animation-stop (source)
;;;###autoload (autoload 'etaf-animation-stop "lisp/etaf-animation" nil nil)
;; Stop animating SOURCE, a ref returned by `etaf-transition', `etaf-spring',
;; `etaf-animation-frames', `etaf-animation-tick' or `etaf-animation-timeline', and keep
;; its value where it is.  Later writes to a transition or spring target no
;; longer animate it.  A non-animated SOURCE signals `etaf-animation-error'.
;;
;; Function: etaf-animation-finish (source)
;;;###autoload (autoload 'etaf-animation-finish "lisp/etaf-animation" nil nil)
;; Stop animating SOURCE by applying its final value now.
;; A transition or spring applies its current target and runs its completion
;; callback when running; a running timeline finishes its remaining steps in
;; order and runs its completion callback; a frame sequence or tick keeps its
;; current value.
;;
;; Function: etaf-animation-active-p (source)
;;;###autoload (autoload 'etaf-animation-active-p "lisp/etaf-animation" nil nil)
;; Return non-nil while SOURCE's animation is subscribed to the shared clock.
;; A resting transition or spring and an unknown source return nil.
;;
;; Function: etaf-animation-interpolate (from to progress)
;;;###autoload (autoload 'etaf-animation-interpolate "lisp/etaf-animation" nil nil)
;; Return the value at PROGRESS (0 to 1) between FROM and TO.
;; PROGRESS 1 returns TO unchanged.  Numbers convert arithmetically, color
;; strings blend in `etaf-animation-color-space', and equal-length lists or
;; vectors convert element-wise while equal non-numbers stand still, so Ebox
;; length values such as `(lh 2)' interpolate in place.  Entries in
;; `etaf-animation-interpolators' run first.
;;
;; Function: etaf-animation-quantize (value step)
;;;###autoload (autoload 'etaf-animation-quantize "lisp/etaf-animation" nil nil)
;; Snap numeric elements of VALUE to multiples of positive STEP.
;; Lists and vectors quantize element-wise while non-numbers stay unchanged,
;; preventing fine-grained face or image cache churn.  Non-positive STEP
;; signals `etaf-animation-error'.
;;
;; Variable: etaf-animation-enabled
;; Whether animations interpolate over time.  When nil, new transitions and
;; springs apply their target immediately, running transitions and springs snap
;; to their target, non-looping timelines finish immediately, and frame
;; sequences or ticks hold their current value.  Setting it back to t does not
;; restart stopped runs.
;;
;; Variable: etaf-animation-frame-rate
;; Display clock rate in frames per second for running animations.
;; A positive upper bound; one clock serves every running animation.  Changing it
;; applies to the running clock.
;;
;; Each publication yields a full period before the next sample.  Keyboard input
;; does not suppress sampling; elapsed time advances without catch-up frames.
;; Lisp and redisplay still share Emacs's main thread, so expensive scenes must
;; use a lower rate and bounded per-frame work.
;;
;; Variable: etaf-animation-paused
;; While non-nil the shared clock stops advancing: running animations hold
;; their displayed value and keep their progress, and clearing it resumes
;; exactly where they stopped.  Unlike `etaf-animation-enabled', pausing does
;; not resolve or stop a run.
;;
;; Variable: etaf-animation-speed
;; Animation speed multiplier, a positive number.  2 advances every animation
;; twice as fast and 0.5 half as fast; a change applies from the next tick
;; without moving a run's progress.
;;
;; Variable: etaf-animation-color-space
;; Color space used by `etaf-animation-interpolate': `rgb' (default) or `oklab'.
;;
;; Variable: etaf-animation-pause-hidden
;; When non-nil, animations owned by a mounted Runtime hold their progress
;; while that Runtime's buffer has no visible window, resuming seamlessly once
;; shown again.  Default nil.
;;
;; Variable: etaf-animation-spring-presets
;; Alist of (NAME . PLIST) spring presets (`snappy', `gentle', `bouncy',
;; `stiff') supplying `:stiffness', `:damping' and `:mass' for `etaf-spring'.
;;
;; Variable: etaf-animation-easings
;; Alist of (NAME . FUNCTION) easing curves mapping progress 0..1 to eased
;; progress.  `etaf-transition' accepts a name from this alist or a function.
;;
;; Variable: etaf-animation-interpolators
;; Ordered ((PREDICATE . FUNCTION) ...) consulted before built-in conversion.
;; PREDICATE takes FROM and TO; FUNCTION takes FROM, TO and PROGRESS.
;;
;; Error: etaf-animation-error
;; Invalid ETAF animation operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-animation-example-open ()
;;;###autoload (autoload 'etaf-animation-example-open "etaf" nil t)
;; Mount the twenty-panel animation theatre and return its buffer; display it
;; when called interactively.  Includes pause, speed, frame-rate, theme and
;; native editing controls.  Cards reflow from four columns to one, controls
;; wrap, and content scrolls vertically.  Use at least 28 columns by 12 lines;
;; smaller windows clip the minimum canvas.  Only one theatre
;; owns the shared clock controls; unmount restores the previous clock settings.
;;
;;
;; --- Consolidated from etaf-data ---
;; Error: etaf-async-error
;; Invalid asynchronous adapter or timeout; parent is etaf-reactive-error.
;; Error: etaf-async-timeout
;; Asynchronous wait exceeded its timeout; parent is etaf-async-error.
;; Error: etaf-async-cancelled
;; Pending work was cancelled; parent is etaf-async-error.
;; These conditions are recorded in Data error state. Cancellation or
;; timeout never certifies rollback of external writes.
;;
;; Function: etaf-async (start)
;;;###autoload (autoload 'etaf-async "lisp/etaf-async" nil nil)
;; Describe a lazy asynchronous loader using START.
;; Return this value from a Data source operation.  START receives RESOLVE and
;; REJECT functions and may return a zero-argument cancel function.  It starts
;; work without blocking and completes once: RESOLVE takes the ordinary loader
;; result; REJECT takes Emacs condition data.  Returning nil means the work
;; cannot be cancelled, but obsolete completion is still ignored.
;; The owning Data Controller starts and releases the operation; this is
;; not a standalone promise.  Native timers and processes may call completion
;; functions later on the Emacs thread.
;;
;; Function: etaf-process-run (command &key callback timeout environment directory (output 'string) (coding 'utf-8-unix) name input detached)
;;;###autoload (autoload 'etaf-process-run "lisp/etaf-process" nil nil)
;; Run COMMAND, a list of a program and its arguments, without blocking and
;; return a job.  CALLBACK receives one result plist when the job settles:
;; :status is `exit', `signal', `timeout' or `failed' (the program could not
;; start), :exit the exit code or signal number, :output stdout as a string
;; or, with OUTPUT `json', its parsed value (objects as plists, arrays as
;; lists, null as nil, false as :false; nil when empty or invalid), :stderr
;; the complete standard error text and :message a description for timeouts
;; and failures.  Both streams are read completely after exit.  The callback
;; never runs before this function returns, runs at most once and never
;; after `etaf-process-cancel'.  TIMEOUT seconds stops the process and
;; settles the job as `timeout'.  ENVIRONMENT is a list of "NAME=VALUE"
;; strings overriding `process-environment', DIRECTORY the working
;; directory, CODING the decoding of both streams and NAME the process label.
;; What an exit code or output field means stays with the caller.  To load
;; a Data source, return (etaf-async (lambda (resolve reject)
;; ...)) whose START runs the job and returns a canceller calling
;; `etaf-process-cancel'.  Long-lived interactive processes are out of scope.
;;
;; Function: etaf-process-cancel (job)
;;;###autoload (autoload 'etaf-process-cancel "lisp/etaf-process" nil nil)
;; Stop JOB from `etaf-process-run' without running its callback; return
;; non-nil when JOB had not settled yet.  Its process is deleted.
;;
;; Function: etaf-process-live-p (job)
;;;###autoload (autoload 'etaf-process-live-p "lisp/etaf-process" nil nil)
;; Return non-nil while JOB has neither settled nor been cancelled.
;;
;; Function: etaf-process-make (&rest args)
;;;###autoload (autoload 'etaf-process-make "lisp/etaf-process" nil nil)
;; Create an asynchronous subprocess with the same keyword ARGS as
;; `make-process', encoding command-line arguments safely on Windows (including
;; characters outside the active system codepage) while preserving `:coding' on
;; the process and its `:stderr' pipe.
;;
;; Function: etaf-process-call (program &optional infile destination display &rest args)
;;;###autoload (autoload 'etaf-process-call "lisp/etaf-process" nil nil)
;; Call PROGRAM synchronously with the same arguments as `call-process',
;; encoding command-line arguments safely on Windows while preserving output
;; decoding.
;;
;; Function: etaf-cli-service-package-root (feature marker-file &optional load-file)
;;;###autoload (autoload 'etaf-cli-service-package-root "lisp/etaf-cli-service" nil nil)
;; Resolve the root directory of FEATURE containing MARKER-FILE, handling
;; native-compiled `.eln' files, LOAD-FILE, `locate-library', `package-alist',
;; and `buffer-file-name'.
;;
;; Function: etaf-cli-service-create (&key name program args-fn cwd env timeout-seconds decode-fn)
;;;###autoload (autoload 'etaf-cli-service-create "lisp/etaf-cli-service" nil nil)
;; Create a reusable asynchronous JSON-CLI service handle with per-key
;; superseding cancellation, built-in timeouts, UTF-8 JSON decoding (or custom
;; DECODE-FN), stderr capture, and automatic `etaf-on-scope-dispose' binding when
;; called inside an active ETAF effect scope.
;;
;; Function: etaf-cli-service-p (x)
;;;###autoload (autoload 'etaf-cli-service-p "lisp/etaf-cli-service" nil nil)
;; Return non-nil when X is an `etaf-cli-service' handle.
;;
;; Function: etaf-cli-service-call (service &key args key input timeout on-success on-error)
;;;###autoload (autoload 'etaf-cli-service-call "lisp/etaf-cli-service" nil nil)
;; Run CLI SERVICE asynchronously with ARGS.  A non-nil KEY cancels any prior
;; in-flight invocation for that KEY before starting.  INPUT writes UTF-8 text
;; to stdin; TIMEOUT overrides SERVICE's default timeout; ON-SUCCESS receives
;; decoded stdout and ON-ERROR receives a structured failure plist.
;;
;; Function: etaf-cli-service-cancel (service &optional key)
;;;###autoload (autoload 'etaf-cli-service-cancel "lisp/etaf-cli-service" nil nil)
;; Cancel in-flight request matching KEY (or call id) on SERVICE, or every
;; request when KEY is nil.  Return the number of cancelled requests.
;;
;; Function: etaf-cli-service-cancel-all (service)
;;;###autoload (autoload 'etaf-cli-service-cancel-all "lisp/etaf-cli-service" nil nil)
;; Cancel every in-flight request on SERVICE and return the cancelled count.
;;
;; Function: etaf-cli-service-dispose (service)
;;;###autoload (autoload 'etaf-cli-service-dispose "lisp/etaf-cli-service" nil nil)
;; Dispose SERVICE, cancelling all in-flight processes and timers cleanly.
;; Safe to call repeatedly and from `etaf-on-scope-dispose'.
;;
;; Function: etaf-cli-service-call-sync (service &key args input timeout)
;;;###autoload (autoload 'etaf-cli-service-call-sync "lisp/etaf-cli-service" nil nil)
;; Run CLI SERVICE synchronously with ARGS and optional INPUT and TIMEOUT.
;; Return `(:ok t :value DECODED :exit 0 :stderr TEXT)' or an error plist.
;;
;; Function: etaf-data-cancel (controller)
;;;###autoload (autoload 'etaf-data-cancel "lisp/etaf-data-controller" nil nil)
;; Cancel CONTROLLER's pending request without stopping it; return CONTROLLER.
;; Loaded items remain available.  A cancelled write has unknown external
;; certainty unless its provider already reported a committed result; cancelling
;; its subsequent refresh never changes that known result.
;;
;; Function: etaf-data-controller (source &key query (page 1) (page-size 20) selection auto-load name item-key owner-scope initial-result timeout)
;;;###autoload (autoload 'etaf-data-controller "lisp/etaf-data-controller" nil nil)
;; Create a reactive Data Controller for SOURCE.
;;
;; QUERY, PAGE, PAGE-SIZE, result ITEMS, TOTAL, STATUS, ERROR, and SELECTION are
;; stored in refs.  When AUTO-LOAD is non-nil, the controller loads immediately
;; and reloads after query or pagination refs change.  NAME optionally labels the
;; controller for diagnostics.  ITEM-KEY identifies selection and selected-item
;; state; it defaults to the source's `:item-key' capability when available.
;; When OWNER-SCOPE is supplied, or when a current ETAF Scope exists, the
;; controller's own child Scope is disposed with that owner; otherwise it keeps
;; the detached Scope behavior.  INITIAL-RESULT may be a normalized source result
;; for QUERY/PAGE/PAGE-SIZE; it seeds a successful Controller without another
;; load.  INITIAL-RESULT and AUTO-LOAD are mutually exclusive.
;; TIMEOUT is nil or positive seconds for each asynchronous operation.
;; Loads retain previously accepted items while refreshing, after error and after
;; cancellation.  Stopping the Controller cancels pending work and ignores late
;; completion without undoing external writes.
;;
;; Function: etaf-data-error (controller)
;;;###autoload (autoload 'etaf-data-error "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's observable error ref; read its value with `etaf-value`.
;; The value is nil without a captured failure, otherwise condition data.
;; The controller owns this ref; consumers observe it and do not write it.
;;
;; Error: etaf-data-error
;; Invalid ETAF data operation; parent condition for Data contract failures.
;; Catch with condition-case. This condition is distinct from calling the
;; same-named reader function to inspect a controller's captured failure.
;;
;; Function: etaf-data-item-identity (controller item)
;;;###autoload (autoload 'etaf-data-item-identity "lisp/etaf-data-controller" nil nil)
;; Return ITEM's stable selection identity in CONTROLLER.
;;
;; The identity comes from the Controller's explicit `:item-key', then from its
;; source capability, and otherwise is ITEM itself.
;;
;; Function: etaf-data-items (controller)
;;;###autoload (autoload 'etaf-data-items "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's loaded items ref.
;;
;; Function: etaf-data-load (controller)
;;;###autoload (autoload 'etaf-data-load "lisp/etaf-data-controller" nil nil)
;; Start CONTROLLER's source load; return the synchronous result or nil pending.
;; Loading before first success uses `loading'; later reads use `refreshing' and
;; retain items.  Completion publishes `success', `error' or `cancelled'.
;; Synchronous source errors are recorded and re-signaled.  Asynchronous source
;; errors are recorded; rendering errors still signal from completion.
;; A new load cancels the old request.  Superseding a pending write records unknown
;; external certainty; it does not imply rollback.
;;
;; Function: etaf-data-memory-source (items &key id-key name)
;;;###autoload (autoload 'etaf-data-memory-source "lisp/etaf-data-source" nil nil)
;; Create an in-memory Data source over ITEMS.
;;
;; ID-KEY identifies records for `replace', `update', and `delete' mutations,
;; and is exposed to Data Controllers as the source's stable item identity.
;; NAME optionally labels the source for diagnostics.
;; Queries may be nil, a predicate, a search string, a plist, an alist, or an
;; exact value.  Supported mutations are `insert', `replace', `update', `delete',
;; and `reset'.
;;
;; Function: etaf-data-mutate (controller operation payload)
;;;###autoload (autoload 'etaf-data-mutate "lisp/etaf-data-controller" nil nil)
;; Run source OPERATION with PAYLOAD and then reconcile its result.
;; Synchronous writes return their result.  An asynchronous write returns nil
;; while pending; inspect status and mutation outcome after completion.  A second
;; write is rejected while the first write is pending.  Cancellation, timeout or
;; an unclassified external failure never implies that the write was rolled back.
;;
;; Function: etaf-data-mutate-many (controller operations)
;;;###autoload (autoload 'etaf-data-mutate-many "lisp/etaf-data-controller" nil nil)
;; Apply OPERATIONS to CONTROLLER's source and reconcile once.
;; OPERATIONS is a non-empty list of (OPERATION PAYLOAD) pairs applied in order.
;; A source with the optional `:mutate-batch' capability applies the whole list
;; atomically; any other source runs the v1 `:mutate' callback for each pair.
;; The committed result is a plist whose `:operation' is `mutate-many' with
;; `:results' in order and `:changes' when the results report it.  Signals
;; `etaf-data-error' for an empty or malformed list or an asynchronous source
;; result.  A signaled operation stops the batch, publishes an external-unknown
;; failure outcome carrying the completed results under `:results', and is
;; re-signaled after publication.
;;
;; Function: etaf-data-mutation-outcome (controller)
;;;###autoload (autoload 'etaf-data-mutation-outcome "lisp/etaf-data-controller" nil nil)
;; Return a copy of CONTROLLER's latest mutation outcome envelope.
;;
;; The envelope contains `:certainty' (`committed', `rolled-back', or
;; `external-unknown'), the raw mutation result, and an opaque reconciliation
;; token.  A batch failure additionally carries the completed prefix under
;; `:results'.  While an asynchronous write is outstanding, :pending-p is non-nil and
;; certainty is external-unknown.  After completion :pending-p is nil or absent.
;; The reader tracks mutation changes in reactive Views and effects; callers
;; do not write its state.  Treat the token as opaque.  No outcome means
;; no mutation has started.  Stopped Controllers reject access.
;;
;; Function: etaf-data-next-page (controller)
;;;###autoload (autoload 'etaf-data-next-page "lisp/etaf-data-controller" nil nil)
;; Move CONTROLLER to the next page and return the new page.
;;
;; Function: etaf-data-page (controller)
;;;###autoload (autoload 'etaf-data-page "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's page ref.
;;
;; Function: etaf-data-page-size (controller)
;;;###autoload (autoload 'etaf-data-page-size "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's page-size ref.
;;
;; Function: etaf-data-previous-page (controller)
;;;###autoload (autoload 'etaf-data-previous-page "lisp/etaf-data-controller" nil nil)
;; Move CONTROLLER to the previous page and return the new page.
;;
;; Function: etaf-data-query (controller)
;;;###autoload (autoload 'etaf-data-query "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's query ref.
;;
;; Function: etaf-data-reconciliation-state (controller)
;;;###autoload (autoload 'etaf-data-reconciliation-state "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's current reconciliation state symbol, if any.
;; A committed mutation starts `reconciliation-pending'; its refresh ends in
;; `reconciled' or `reconciliation-error'.  Other outcomes report
;; `rolled-back' or `external-unknown'.  No mutation yet returns nil.
;;
;; Function: etaf-data-retry-reconciliation (controller)
;;;###autoload (autoload 'etaf-data-retry-reconciliation "lisp/etaf-data-controller" nil nil)
;; Reload a committed mutation without replaying its source mutation.
;;
;; The operation is allowed only for a committed outcome whose reconciliation
;; token is pending or failed; unknown and rolled-back outcomes are deliberately
;; not retried.
;; Return the synchronous loaded page, or nil when asynchronous work is pending
;; or no retry is eligible.  Observe status and `etaf-data-reconciliation-state'
;; to distinguish completion.  No automatic write retry is performed.
;;
;; Function: etaf-data-reload (controller)
;;;###autoload (autoload 'etaf-data-reload "lisp/etaf-data-controller" nil nil)
;; Reload CONTROLLER; return the synchronous result or nil while pending.
;;
;; Function: etaf-data-select (controller identity &optional (selected-p t))
;;;###autoload (autoload 'etaf-data-select "lisp/etaf-data-controller" nil nil)
;; Select or deselect IDENTITY in CONTROLLER.
;;
;; When SELECTED-P is nil, remove IDENTITY from the selection.
;;
;; Function: etaf-data-select-one (controller identity)
;;;###autoload (autoload 'etaf-data-select-one "lisp/etaf-data-controller" nil nil)
;; Replace CONTROLLER selection with the single IDENTITY.
;;
;; Use this explicit single-selection operation for tables and list views.  The
;; existing `etaf-data-select' API remains additive for multi-select controls.
;;
;; Function: etaf-data-selected-item (controller &optional item-key)
;;;###autoload (autoload 'etaf-data-selected-item "lisp/etaf-data-controller" nil nil)
;; Return the loaded item matching CONTROLLER's first selected identity.
;;
;; ITEM-KEY overrides the function supplied to `etaf-data-controller'.  When no
;; key function is available, item identity is compared directly.  Return nil
;; when the selection or current page has no matching item.
;;
;; Function: etaf-data-selected-ref (controller identity)
;;;###autoload (autoload 'etaf-data-selected-ref "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's stable boolean selection ref for IDENTITY.
;;
;; The returned ref changes only when IDENTITY enters or leaves the controller's
;; selection.  Repeated calls for the same identity return the same ref for the
;; controller lifetime.  Updates made through the selection APIs or by writing
;; the public `etaf-data-selection' ref directly are both reflected.
;;
;; Function: etaf-data-selection (controller)
;;;###autoload (autoload 'etaf-data-selection "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's selected identity list ref.
;;
;; Function: etaf-data-set-page (controller page)
;;;###autoload (autoload 'etaf-data-set-page "lisp/etaf-data-controller" nil nil)
;; Set CONTROLLER page to PAGE and return PAGE.
;;
;; Function: etaf-data-set-page-size (controller page-size)
;;;###autoload (autoload 'etaf-data-set-page-size "lisp/etaf-data-controller" nil nil)
;; Set CONTROLLER page size to PAGE-SIZE and return PAGE-SIZE.
;;
;; Function: etaf-data-set-query (controller query)
;;;###autoload (autoload 'etaf-data-set-query "lisp/etaf-data-controller" nil nil)
;; Set CONTROLLER query to QUERY and return QUERY.
;;
;; Function: etaf-data-source (&rest capabilities)
;;;###autoload (autoload 'etaf-data-source "lisp/etaf-data-source" nil nil)
;; Create a Data source from callable CAPABILITIES.
;;
;; CAPABILITIES is a plist.  `:load' is required and receives QUERY, PAGE, and
;; PAGE-SIZE.  It must return a plist containing at least `:items', and may return
;; `:total', `:page', and `:page-size'.  `:mutate' is optional and receives
;; OPERATION and PAYLOAD; it may return either a plain result (treated as
;; committed) or a tagged commit-certainty outcome plist carrying `:certainty'
;; (`committed', `rolled-back' or `external-unknown'), `:result' for committed
;; writes, and `:error' condition data for rolled-back writes.  An optional
;; `:mutate-batch' capability receives a list of (OPERATION PAYLOAD) pairs and
;; returns one result per pair; a transactional backend turns the list into one
;; atomic write and `etaf-data-mutate-many' reconciles the Controller once for
;; the batch.  `:dispose' is optional and runs when the owning controller stops.
;; `:item-key' optionally returns stable selection identity for one item.
;; `:provider' may name the source in observation reports and defaults to `data'.
;; Load and mutation callbacks may instead return `etaf-async'; resolve with the
;; ordinary result or certainty outcome and reject with condition data.
;; A rejection, cancellation or timeout leaves external write certainty unknown.
;; Each Controller owns its source disposal; use separate source lifecycles for
;; independent Controllers.
;;
;; Function: etaf-data-source-capabilities (source)
;;;###autoload (autoload 'etaf-data-source-capabilities "lisp/etaf-data-source" nil nil)
;; Return a fresh plist of SOURCE's supported :load, :mutate, :mutate-batch,
;; :dispose, :item-key, :provider and :name entries when present.
;; Callbacks
;; and metadata retain identity; replacing entries leaves SOURCE unchanged.
;; Use to compose an adapter with etaf-data-source without inspecting private
;; representation. Preserve callback inputs/results and forward disposal.
;; The adapted source has one owning Controller; do not give its underlying
;; source another owner. Reading capabilities starts no work and transfers
;; no ownership. Invalid sources signal wrong-type-argument.
;;
;; Function: etaf-data-source-load-page (source &optional query page page-size)
;;;###autoload (autoload 'etaf-data-source-load-page "lisp/etaf-data-source" nil nil)
;; Load and normalize one SOURCE page without creating a Controller.
;; QUERY is passed through unchanged.  PAGE and PAGE-SIZE default to 1 and 20.
;; This public preparation boundary performs no reactive publication; callers may
;; use its result as `:initial-result' for `etaf-data-controller'.
;; Only synchronous sources are supported; an asynchronous descriptor signals
;; `etaf-async-error' without starting its work.
;;
;; Function: etaf-data-status (controller)
;;;###autoload (autoload 'etaf-data-status "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's status ref.
;;
;; The status is idle, loading, refreshing, success, error or cancelled.
;; Read-only reloads use refreshing after an accepted result; writes use loading.
;; Previous items remain readable until a successful load replaces them.
;;
;; Function: etaf-data-stop (controller)
;;;###autoload (autoload 'etaf-data-stop "lisp/etaf-data-controller" nil nil)
;; Stop CONTROLLER, dispose its Scope, and return cleanup errors.
;;
;; Error: etaf-data-stopped-error
;; ETAF data controller has been stopped
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-data-total (controller)
;;;###autoload (autoload 'etaf-data-total "lisp/etaf-data-controller" nil nil)
;; Return CONTROLLER's total matching item count ref.
;;
;; Function: etaf-list-cache-create (&key interval grace max-backoff stop-codes)
;;;###autoload (autoload 'etaf-list-cache-create "lisp/etaf-list-cache" nil nil)
;; Return a list cache with INTERVAL seconds of freshness and GRACE seconds.
;; A session keeps one cache and stores each list under its own key together
;; with the time it arrived, so a list can be shown at once and compared with a
;; fresh reply in the background (stale-while-revalidate).  INTERVAL defaults
;; to 120 and GRACE to 3: no background refresh starts in the first GRACE
;; seconds after the cache is started or armed.  Failed refreshes back off
;; (doubling up to MAX-BACKOFF seconds, default 1800) and one that fails with
;; a STOP-CODE (auth and blocked by default) pauses them until a load
;; succeeds.
;;
;; Function: etaf-list-cache-put (cache key rows total &key version at)
;;;###autoload (autoload 'etaf-list-cache-put "lisp/etaf-list-cache" nil nil)
;; Cache ROWS and TOTAL under KEY and return the stored entry.
;; The entry records its arrival time, which is what the staleness rule and the
;; background refresh order read; the backend reply stays the source of truth.
;; VERSION, when the backend offers a version token, is stored so a caller can
;; send it with the next request. AT optionally supplies a persisted observation
;; time (nonnegative seconds since epoch); future times are clamped to now.
;; Omitting AT records the current time. Invalid AT leaves the cache unchanged.
;;
;; Function: etaf-list-cache-version (cache key)
;;;###autoload (autoload 'etaf-list-cache-version "lisp/etaf-list-cache" nil nil)
;; Return KEY's stored version token, or nil.
;;
;; Function: etaf-list-cache-touch (cache key &optional version)
;;;###autoload (autoload 'etaf-list-cache-touch "lisp/etaf-list-cache" nil nil)
;; Mark KEY's entry as just checked without replacing its rows.
;; A backend that answers that nothing changed for a conditional request
;; reports it here, so the entry is fresh again and no repaint happens.
;;
;; Function: etaf-list-cache-note-success (cache)
;;;###autoload (autoload 'etaf-list-cache-note-success "lisp/etaf-list-cache" nil nil)
;; Record that a load succeeded: clear the failure backoff and any pause.
;;
;; Function: etaf-list-cache-note-failure (cache &optional code)
;;;###autoload (autoload 'etaf-list-cache-note-failure "lisp/etaf-list-cache" nil nil)
;; Record that a load failed with error CODE and throttle the retries.
;; An unknown CODE backs the next attempt off; a stop-code (auth, blocked)
;; pauses background refreshes until a load succeeds.
;;
;; Function: etaf-list-cache-blocked-p (cache)
;;;###autoload (autoload 'etaf-list-cache-blocked-p "lisp/etaf-list-cache" nil nil)
;; Return non-nil when CACHE paused background refreshes until a load succeeds.
;;
;; Function: etaf-list-cache-retry-at (cache)
;;;###autoload (autoload 'etaf-list-cache-retry-at "lisp/etaf-list-cache" nil nil)
;; Return the time before which CACHE starts no background refresh, or nil.
;;
;; Function: etaf-list-cache-entry (cache key)
;;;###autoload (autoload 'etaf-list-cache-entry "lisp/etaf-list-cache" nil nil)
;; Return KEY's cached entry (:rows :total :at), or nil.
;;
;; Function: etaf-list-cache-rows (cache key)
;;;###autoload (autoload 'etaf-list-cache-rows "lisp/etaf-list-cache" nil nil)
;; Return KEY's cached rows, or nil.
;;
;; Function: etaf-list-cache-total (cache key)
;;;###autoload (autoload 'etaf-list-cache-total "lisp/etaf-list-cache" nil nil)
;; Return KEY's cached total, or 0.
;;
;; Function: etaf-list-cache-stale-p (cache key &optional now interval)
;;;###autoload (autoload 'etaf-list-cache-stale-p "lisp/etaf-list-cache" nil nil)
;; Return non-nil when KEY's entry is older than INTERVAL seconds.
;; NOW defaults to the current time and INTERVAL to the cache's own interval;
;; a key without an entry is missing rather than stale.
;;
;; Function: etaf-list-cache-unchanged-p (cache key rows total)
;;;###autoload (autoload 'etaf-list-cache-unchanged-p "lisp/etaf-list-cache" nil nil)
;; Return non-nil when ROWS and TOTAL equal what KEY already holds.
;; A caller uses this to leave the page untouched when a background reply did
;; not change anything.
;;
;; Function: etaf-list-cache-next (cache keys &optional now interval)
;;;###autoload (autoload 'etaf-list-cache-next "lisp/etaf-list-cache" nil nil)
;; Return the KEY that a background refresh should load next, or nil.
;; KEYS is the caller's ordered list of candidates; the stalest stale entry
;; comes first, and when every entry is fresh the first KEY without an entry is
;; warmed.  Nil while the cache is busy, inside its grace period, or when every
;; KEY is fresh and cached, so one refresh runs at a time.
;;
;; Function: etaf-list-cache-start (cache)
;;;###autoload (autoload 'etaf-list-cache-start "lisp/etaf-list-cache" nil nil)
;; Start CACHE: begin its grace period and allow background refreshes.
;; A caller that already runs its own timer starts the cache once and then asks
;; `etaf-list-cache-next' what to load.
;;
;; Function: etaf-list-cache-arm (cache function &key interval)
;;;###autoload (autoload 'etaf-list-cache-arm "lisp/etaf-list-cache" nil nil)
;; Arm CACHE to call FUNCTION every INTERVAL seconds until disarmed.
;; Uses INTERVAL, or the cache's own interval.  Arming again replaces the
;; previous timer and restarts the grace period; FUNCTION takes no arguments
;; and usually loads the key `etaf-list-cache-next' returns.
;;
;; Function: etaf-list-cache-armed-p (cache)
;;;###autoload (autoload 'etaf-list-cache-armed-p "lisp/etaf-list-cache" nil nil)
;; Return non-nil when CACHE has a background refresh timer armed.
;;
;; Function: etaf-list-cache-busy-p (cache)
;;;###autoload (autoload 'etaf-list-cache-busy-p "lisp/etaf-list-cache" nil nil)
;; Return non-nil when CACHE has a background refresh in flight.
;;
;; Function: etaf-list-cache-set-busy (cache busy)
;;;###autoload (autoload 'etaf-list-cache-set-busy "lisp/etaf-list-cache" nil nil)
;; Record that CACHE has, or has not, a background refresh in flight.
;;
;; Function: etaf-list-cache-disarm (cache)
;;;###autoload (autoload 'etaf-list-cache-disarm "lisp/etaf-list-cache" nil nil)
;; Stop CACHE's background refresh and clear its busy marker.
;; Call it when the owning session is disposed; a disarmed cache reports no
;; background work even after its entries grow old.
;;
;; Error: etaf-store-error
;; Invalid ETAF Store operation; parent is `etaf-reactive-error'.
;;
;; Function: etaf-store-create (initial-state &key name)
;;;###autoload (autoload 'etaf-store-create "lisp/etaf-store" nil nil)
;; Create a path-level fine-grained reactive store from keyword plist INITIAL-STATE.
;; NAME optionally labels diagnostics.  Updating one nested path notifies only
;; observers of that path, its ancestors, and its descendants.
;;
;; Function: etaf-store-p (x)
;;;###autoload (autoload 'etaf-store-p "lisp/etaf-store" nil nil)
;; Return non-nil when X is an `etaf-store'.
;;
;; Function: etaf-store-get (store &rest path)
;;;###autoload (autoload 'etaf-store-get "lisp/etaf-store" nil nil)
;; Read value at keyword PATH in STORE and subscribe only to that path.
;; PATH may be keyword arguments (`:user :name') or a keyword list (`(:user :name)').
;;
;; Function: etaf-store-set (store path value)
;;;###autoload (autoload 'etaf-store-set "lisp/etaf-store" nil nil)
;; Set keyword PATH in STORE to VALUE, notifying only affected path subscribers.
;; Unchanged values under `equal' perform no notifications.  Return VALUE.
;;
;; Function: etaf-store-update (store path function &rest arguments)
;;;###autoload (autoload 'etaf-store-update "lisp/etaf-store" nil nil)
;; Replace PATH in STORE with FUNCTION applied to its current value and ARGUMENTS.
;;
;; Function: etaf-store-patch (store &rest pairs)
;;;###autoload (autoload 'etaf-store-patch "lisp/etaf-store" nil nil)
;; Apply alternating PATH VALUE PAIRS to STORE inside one reactive batch.
;;
;; Function: etaf-store-select (store path &optional projector)
;;;###autoload (autoload 'etaf-store-select "lisp/etaf-store" nil nil)
;; Return a scoped `etaf-computed' reading PATH in STORE (optionally mapped
;; through PROJECTOR) comparing results with `equal'.
;;
;; Function: etaf-store-snapshot (store)
;;;###autoload (autoload 'etaf-store-snapshot "lisp/etaf-store" nil nil)
;; Return an untracked deep copy of STORE's current root plist.
;;
;; Function: etaf-store-reset (store &optional (new-state nil supplied-p))
;;;###autoload (autoload 'etaf-store-reset "lisp/etaf-store" nil nil)
;; Reset STORE to NEW-STATE (or its initial state) inside one reactive batch,
;; notifying only paths whose values actually changed.
;;
;;
;; --- Consolidated from etaf-db ---
;; Function: etaf-db-available-p ()
;;;###autoload (autoload 'etaf-db-available-p "lisp/etaf-db-conn" nil nil)
;; Return non-nil when this Emacs build provides native SQLite support.
;;
;; Function: etaf-db-close (db-or-path)
;;;###autoload (autoload 'etaf-db-close "lisp/etaf-db-conn" nil nil)
;; Close any pooled SQLite connection associated with DB-OR-PATH (a v2 handle,
;; a v1 database descriptor, or a file path string) and return non-nil if closed.
;;
;; Function: etaf-db-close-all ()
;;;###autoload (autoload 'etaf-db-close-all "lisp/etaf-db-conn" nil nil)
;; Close every pooled SQLite connection (file-backed and `:memory:') and clear
;; the pool.  Return the number of connections closed.
;;
;; Function: etaf-db-column (id sql-name &key (type 'any) nullable primary)
;;;###autoload (autoload 'etaf-db-column "lisp/etaf-db-store" nil nil)
;; Declare a SQLite column with semantic ID and physical SQL-NAME.
;;
;; TYPE is one of `integer', `real', `text', `blob', or `any'.  NULLABLE allows
;; SQL NULL values.  PRIMARY marks the column as the table's identity; pass its
;; semantic ID as the table's PRIMARY-KEY so the source knows it.  SQL-NAME is
;; validated once and never comes from a runtime query.
;;
;; Error: etaf-db-commit-unknown
;; SQLite commit outcome is unknown
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-count (db table &key where)
;;;###autoload (autoload 'etaf-db-count "lisp/etaf-db-query" nil nil)
;; Return the integer count of rows in TABLE on DB matching optional WHERE AST.
;;
;; Function: etaf-db-database (file table)
;;;###autoload (autoload 'etaf-db-database "lisp/etaf-db-store" nil nil)
;; Describe SQLite FILE using typed TABLE metadata.
;;
;; Function: etaf-db-define-schema (name &key (version 1) tables migrations)
;;;###autoload (autoload 'etaf-db-define-schema "lisp/etaf-db-schema" nil nil)
;; Define and register a multi-table SQLite schema named NAME with integer
;; VERSION (`PRAGMA user_version'), declarative TABLES (columns, composite
;; primary keys, secondary indexes, and `:fts' FTS5 specs), and ordered
;; MIGRATIONS run inside a transaction when upgrading existing databases.
;;
;; Function: etaf-db-delete (db table &key where)
;;;###autoload (autoload 'etaf-db-delete "lisp/etaf-db-query" nil nil)
;; Delete rows from TABLE on DB matching optional WHERE AST and return the
;; affected row count.
;;
;; Error: etaf-db-error
;; Invalid ETAF DB operation
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-exec (db sql &optional params)
;;;###autoload (autoload 'etaf-db-exec "lisp/etaf-db-query" nil nil)
;; Execute a parameterized SQL statement with optional PARAMS list on DB's
;; pooled connection and return the affected row count.
;;
;; Function: etaf-db-fts-rebuild (db table)
;;;###autoload (autoload 'etaf-db-fts-rebuild "lisp/etaf-db-query" nil nil)
;; Rebuild TABLE's declared FTS5 virtual table index from current table rows.
;;
;; Function: etaf-db-fts-search (db table query &key where columns limit offset literal snippet-column)
;;;###autoload (autoload 'etaf-db-fts-search "lisp/etaf-db-query" nil nil)
;; Run an FTS5 full-text search on TABLE's declared `:fts' index for QUERY,
;; ranked by `bm25'.  Returns row plists including `:_rank' and optional
;; `:_snippet' when SNIPPET-COLUMN is given.  Pass `:literal t' to quote tokens.
;;
;; Function: etaf-db-handle-file (db)
;;;###autoload (autoload 'etaf-db-handle-file "lisp/etaf-db-conn" nil nil)
;; Return the canonical file path string or `:memory:' for v2 handle DB.
;;
;; Function: etaf-db-handle-p (object)
;;;###autoload (autoload 'etaf-db-handle-p "lisp/etaf-db-conn" nil nil)
;; Return non-nil when OBJECT is an `etaf-db' v2 database handle.
;;
;; Function: etaf-db-initialize (database)
;;;###autoload (autoload 'etaf-db-initialize "lisp/etaf-db-store" nil nil)
;; Create DATABASE's table if it does not exist and return DATABASE.
;; When the table already exists, columns the descriptor has gained are added
;; in place as long as they are nullable; a missing primary or declared
;; non-nullable column signals `etaf-db-schema-error'.
;;
;; Function: etaf-db-insert (db table row)
;;;###autoload (autoload 'etaf-db-insert "lisp/etaf-db-query" nil nil)
;; Insert ROW (plist, alist, or hash table) into TABLE on DB and return the
;; affected row count.
;;
;; Function: etaf-db-open (file &optional schema)
;;;###autoload (autoload 'etaf-db-open "lisp/etaf-db-schema" nil nil)
;; Open or reuse a pooled WAL SQLite connection for FILE (file path or
;; `:memory:'), configure safe PRAGMAs (`busy_timeout=5000', `journal_mode=WAL',
;; `synchronous=NORMAL', `foreign_keys=ON'), initialize/migrate optional SCHEMA,
;; and return an `etaf-db' v2 handle.
;;
;; Function: etaf-db-open-p (db-or-path)
;;;###autoload (autoload 'etaf-db-open-p "lisp/etaf-db-conn" nil nil)
;; Return non-nil when DB-OR-PATH currently has an open pooled connection.
;;
;; Function: etaf-db-pool-size ()
;;;###autoload (autoload 'etaf-db-pool-size "lisp/etaf-db-conn" nil nil)
;; Return the number of open SQLite connections currently held in the pool.
;;
;; Function: etaf-db-query-raw (db sql &optional params)
;;;###autoload (autoload 'etaf-db-query-raw "lisp/etaf-db-query" nil nil)
;; Execute a parameterized SQL query with optional PARAMS list on DB's pooled
;; connection and return raw result rows as a list of lists.
;;
;; Error: etaf-db-schema-error
;; Invalid ETAF DB schema
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-schema-version (db)
;;;###autoload (autoload 'etaf-db-schema-version "lisp/etaf-db-schema" nil nil)
;; Return the integer `PRAGMA user_version' currently stored in DB.
;;
;; Function: etaf-db-select (db table &key where columns order-by limit offset group-by distinct)
;;;###autoload (autoload 'etaf-db-select "lisp/etaf-db-query" nil nil)
;; Select rows from TABLE on DB as a list of semantic plists.  Supports
;; structured `:where' AST (`=', `!=', `<', `<=', `>', `>=', `in', `between',
;; `like', `is-null', `not-null', `and', `or', `not'), `:columns', `:order-by',
;; `:limit', `:offset', `:group-by', and `:distinct'.
;;
;; Function: etaf-db-select-one (db table &key where columns order-by)
;;;###autoload (autoload 'etaf-db-select-one "lisp/etaf-db-query" nil nil)
;; Select the first row from TABLE on DB matching WHERE as a plist, or nil.
;;
;; Function: etaf-db-source (database)
;;;###autoload (autoload 'etaf-db-source "lisp/etaf-db-store" nil nil)
;; Return an `etaf-data-source' backed by v1 single-table DATABASE.
;;
;; The source accepts equality plist/alist queries and supports `insert',
;; `replace', `update', `upsert', and `delete' mutations.  `upsert' inserts a
;; row or updates the existing row with the same primary key; `replace' and
;; `update' fail when the identity is missing.  The source exposes its
;; primary key as the Data Controller `:item-key' capability.  Single
;; mutations (`:mutate') return commit-certainty outcome envelopes carrying
;; `:certainty' (`committed', `rolled-back', or `external-unknown'), the
;; mutation result (operation, affected row count, and identity when
;; applicable), `:error' on failure, and an opaque reconciliation token.
;; The source also exposes an atomic `:mutate-batch' capability: it receives a
;; list of (OPERATION PAYLOAD) pairs, applies them in one transaction, and
;; returns one result per operation; a signaled operation rolls the whole batch
;; back.  Every operation uses a short connection; controllers remain the owner
;; of reactive state and lifecycle.
;;
;; Function: etaf-db-table (id columns &optional primary-key)
;;;###autoload (autoload 'etaf-db-table "lisp/etaf-db-store" nil nil)
;; Declare table ID from COLUMNS and optional PRIMARY-KEY semantic ID; without
;; it the table has no identity, and the mutations that need one are rejected.
;;
;; Function: etaf-db-table-columns (db table)
;;;###autoload (autoload 'etaf-db-table-columns "lisp/etaf-db-schema" nil nil)
;; Return the list of existing physical column names of TABLE in DB, or nil.
;;
;; Function: etaf-db-table-source (db table)
;;;###autoload (autoload 'etaf-db-table-source "lisp/etaf-db-store" nil nil)
;; Return an `etaf-data-source' over TABLE in v2 pooled handle DB.
;;
;; Error: etaf-db-unavailable
;; SQLite is unavailable
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-db-update (db table row &key where)
;;;###autoload (autoload 'etaf-db-update "lisp/etaf-db-query" nil nil)
;; Update declared columns from ROW in TABLE on DB matching WHERE (or ROW's
;; primary key when WHERE is nil) and return the affected row count.
;;
;; Function: etaf-db-upsert (db table row &key conflict-columns)
;;;###autoload (autoload 'etaf-db-upsert "lisp/etaf-db-query" nil nil)
;; Insert ROW into TABLE on DB or update existing row on primary-key conflict
;; (single or composite) or CONFLICT-COLUMNS, returning the affected row count.
;;
;; Macro: etaf-db-with-transaction (db &rest body)
;;;###autoload (autoload 'etaf-db-with-transaction "lisp/etaf-db-query" nil nil 'macro)
;; Execute BODY inside a SQLite transaction on DB with nested `SAVEPOINT'
;; support, committing/releasing on normal exit and rolling back on error/quit.
;;
;;
;; --- Consolidated from etaf-gpu ---
;; Function: etaf-gpu-available-p (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-gpu-available-p "lisp/etaf-gpu-backend" nil nil)
;; Return non-nil when hardware GPU rendering is available for BUFFER-OR-NAME.
;;
;; Function: etaf-gpu-info (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-gpu-info "lisp/etaf-gpu-backend" nil nil)
;; Return a diagnostic plist for BUFFER-OR-NAME's active GPU renderer, or nil.
;;
;; Function: etaf-gpu-host-pixel-bounds (runtime host-ref &optional pixel-width pixel-height)
;;;###autoload (autoload 'etaf-gpu-host-pixel-bounds "lisp/etaf-gpu-backend" nil nil)
;; Return frame-relative pixel bounds plist for HOST-REF in GPU RUNTIME, or nil.
;; Returns nil when RUNTIME is not actively using the exclusive GPU renderer or
;; has no visible window.  Optional PIXEL-WIDTH and PIXEL-HEIGHT override the
;; measured Host pixel dimensions.
;;

;;
;; --- Headless Host Primitives (Color, Theme, Editor, Field, Canvas, SVG, Grids, Drop) ---
;; Function: etaf-color-hex (color)
;;;###autoload (autoload 'etaf-color-hex "lisp/etaf-color" nil nil)
;; Return COLOR as `#RRGGBB', or nil when Emacs cannot resolve it.
;;
;; Function: etaf-color-luminance (color)
;;;###autoload (autoload 'etaf-color-luminance "lisp/etaf-color" nil nil)
;; Return the WCAG linearized relative luminance of COLOR, or nil when unresolved.
;;
;; Function: etaf-state-hover-shift (color)
;;;###autoload (autoload 'etaf-state-hover-shift "lisp/etaf-color" nil nil)
;; Return COLOR shifted for a tonal or ghost control's hover fill.
;;
;; Function: etaf-state-hover-deepen (color)
;;;###autoload (autoload 'etaf-state-hover-deepen "lisp/etaf-color" nil nil)
;; Return COLOR shifted for a filled control's hover fill.
;;
;; Function: etaf-style-border (value &optional width)
;;;###autoload (autoload 'etaf-style-border "lisp/etaf-color" nil nil)
;; Return canonical border VALUE from a semantic ETAF Theme value.
;; Optional WIDTH is the border thickness in pixels (default 1).
;;
;; Function: etaf-color-mix (from to amount)
;;;###autoload (autoload 'etaf-color-mix "lisp/etaf-color" nil nil)
;; Return FROM mixed AMOUNT of the way toward TO, both #RRGGBB strings.
;; AMOUNT is a fraction between 0 and 1.  A colour written in any other
;; spelling is returned unchanged, so a Theme that names a colour stays
;; usable.  Applications use it to derive hover, selection and surface steps
;; from the frame's own colours instead of carrying a second palette.
;;
;; Function: etaf-color-contrast (from to)
;;;###autoload (autoload 'etaf-color-contrast "lisp/etaf-color" nil nil)
;; Return the WCAG contrast ratio between FROM and TO, from 1 to 21.  Both
;; are #RRGGBB strings; a colour in any other spelling answers 0, which reads
;; as a colour nobody measured.  Applications use it to check a derived
;; hover, selected or code colour against the surface it is painted on.
;;
;; Function: etaf-color-legible (color background &optional ratio)
;;;###autoload (autoload 'etaf-color-legible "lisp/etaf-color" nil nil)
;; Return COLOR made readable on BACKGROUND, keeping its hue.  COLOR is mixed
;; toward black on a light surface and toward white on a dark one until it
;; reaches RATIO (default 4.5, the WCAG AA ratio for body text).  A colour
;; that already passes, and one written in another spelling, comes back
;; unchanged.  A page that renders with colours from elsewhere, such as the
;; frame's syntax faces, passes them through this so they stay readable on its
;; own surface.
;;
;; Function: etaf-theme-tokens (palette)
;;;###autoload (autoload 'etaf-theme-tokens "lisp/etaf-color" nil nil)
;; Return the catalog's color Theme tokens for application PALETTE, a plist
;; of #RRGGBB roles: `:bg' and `:fg' are required; `:panel', `:track',
;; `:border', `:muted', `:dim', `:accent', `:accent-fg', `:accent-soft' and
;; the status roles `:success', `:warning', `:danger', `:info' and `:important'
;; (each with `-bg' and `-border' variants) are derived when omitted.  Append
;; the result to the application's own Theme keys and provide it with
;; `etaf-theme-provide'; a key placed before the result overrides it, since
;; the first value of a key wins.  An unknown role, a non-string value or a
;; missing `:bg' or `:fg' signals `wrong-type-argument'.
;;
;; Function: etaf-host-theme-palette (&rest options)
;;;###autoload (autoload 'etaf-host-theme-palette "lisp/etaf-host-theme" nil nil)
;; Return a semantic color palette plist derived from the active Emacs frame
;; faces or explicit curated seeds.  OPTIONS accepts `:mode' (`auto',
;; `appearance', `dark' or `light'), `:frame', `:curated', `:calm-dark',
;; `:aliases', `:extras' and explicit color seeds (`:bg', `:fg', `:accent', `:surface-1',
;; `:surface-2', `:surface-3', `:sunken', `:ink-2', `:ink-3', `:border',
;; `:border-subtle', `:border-strong', `:select', `:hover', `:track', `:ok',
;; `:warn', `:danger', `:info', `:important' and their `-soft'/`-border'
;; variants).  Calms neon dark-mode accents in OKLCH space, enforces WCAG AA
;; legibility, and caches results with shared `enable-theme-functions'
;; invalidation.
;;
;; Function: etaf-host-theme-tokens (&rest options)
;;;###autoload (autoload 'etaf-host-theme-tokens "lisp/etaf-host-theme" nil nil)
;; Return a complete catalog Theme token plist built from
;; `etaf-host-theme-palette' and projected through `etaf-theme-tokens'.
;; Accepts all palette OPTIONS plus `:palette' (reuse a precomputed palette)
;; and `:overrides' (a Theme plist prepended so application keys win).
;;
;; Function: etaf-host-theme-css-vars (&rest options)
;;;###autoload (autoload 'etaf-host-theme-css-vars "lisp/etaf-host-theme" nil nil)
;; Return an ECSS `--etaf-*' custom-property declaration plist derived from
;; `etaf-host-theme-palette' (or a precomputed `:palette'), suitable for
;; `ecss-compute-style' `:declarations' or root Component `:styles' rules.
;;
;; Function: etaf-host-theme-ref (&rest options)
;;;###autoload (autoload 'etaf-host-theme-ref "lisp/etaf-host-theme" nil nil)
;; Return a reactive `etaf-computed' holding host-adaptive Theme tokens from
;; `etaf-host-theme-tokens'.  Accepts `:mode-ref' (reactive mode source),
;; `:transform' (function of `(palette tokens)' returning the final Theme
;; plist) and `:name', updating automatically on Emacs theme switches.
;;
;; Variable: etaf-theme-family
;; Default paired Light/Dark dual-theme family symbol across ETAF applications
;; (`paper' Warm Paper / Espresso by default; 18 built-in families: `paper',
;; `linear', `github', `catppuccin', `rose-pine', `everforest', `nord',
;; `tokyo-night', `gruvbox', `solarized', `document', `bookshop', `amber',
;; `bili', `ncm', `youtube', `cinema', `telegram', plus `native' for raw Emacs
;; faces and user-registered symbols in `etaf-custom-themes').
;;
;; Variable: etaf-theme-appearance
;; Light/dark appearance policy (`auto' by default, matching the active host
;; surface or Emacs frame light/dark background; `light' or `dark' pins it).
;;
;; Variable: etaf-custom-themes
;; Declarative alist of user-defined (or overridden) paired Light/Dark theme
;; families `(SYMBOL :label STR :light (:bg ... :fg ... :accent ...) :dark (...))'.
;; Only `:bg', `:fg' and `:accent' are required per mode; all 35+ semantic
;; surface, ink, border, status, jewel and heatmap roles are derived with WCAG
;; AA contrast guarantees.
;;
;; Function: etaf-theme-families ()
;;;###autoload (autoload 'etaf-theme-families "lisp/etaf-dual-theme" nil nil)
;; Return the ordered alist of available dual-theme families (18 built-in
;; Light/Dark pairs, user `etaf-custom-themes', and `native') with display
;; metadata `(:label :light-label :dark-label :custom-p)'.
;;
;; Function: etaf-register-theme (family &rest spec)
;;;###autoload (autoload 'etaf-register-theme "lisp/etaf-dual-theme" nil nil)
;; Register or update a paired Light/Dark theme FAMILY with plist SPEC
;; (`:label', `:light', `:dark'), validate color seeds, and repaint live views.
;;
;; Function: etaf-dual-theme-set (&rest args)
;;;###autoload (autoload 'etaf-dual-theme-set "lisp/etaf-dual-theme" nil nil)
;; Update `:family' (`etaf-theme-family') and/or `:appearance'
;; (`etaf-theme-appearance') in one reactive batch and return `(FAMILY . APPEARANCE)'.
;;
;; Function: etaf-register-app-theme (app &rest props)
;;;###autoload (autoload 'etaf-register-app-theme "lisp/etaf-dual-theme" nil nil)
;; Provision or update unified per-application `<app>-theme' configuration for
;; APP (`:default', `:group', `:title', `:derive', `:variable'), hooked
;; automatically to `etaf-app-register-functions'.  Returns `<app>-theme'.
;;
;; Macro: etaf-define-app-theme (app &rest props)
;;;###autoload (autoload 'etaf-define-app-theme "lisp/etaf-dual-theme" nil nil 'macro)
;; Declare compile-time `(defvar <app>-theme)' and register APP's unified
;; per-application theme option via `etaf-register-app-theme'.  Supports both
;; keyword PROPS and positional `(APP DEFAULT-FAMILY [DOCSTRING] &rest PROPS)',
;; plus optional `:generate-helpers', `:prefix', `:family-spec',
;; `:token-overrides', `:error-symbol' and `:mode-var' generating
;; `<prefix>-palette', `<prefix>-color', `<prefix>-theme-defaults' and
;; `<prefix>-theme'.
;;
;; Function: etaf-app-theme-variable (app)
;;;###autoload (autoload 'etaf-app-theme-variable "lisp/etaf-dual-theme" nil nil)
;; Return the Custom theme variable symbol for APP, provisioning it if needed.
;;
;; Function: etaf-app-theme-spec (app &optional override)
;;;###autoload (autoload 'etaf-app-theme-spec "lisp/etaf-dual-theme" nil nil)
;; Resolve `(FAMILY . APPEARANCE)' for APP from its `<app>-theme' user option,
;; optional runtime OVERRIDE, and global `etaf-theme-family' / appearance.
;;
;; Function: etaf-set-app-theme (app value)
;;;###autoload (autoload 'etaf-set-app-theme "lisp/etaf-dual-theme" nil nil)
;; Update APP's `<app>-theme' option to VALUE (`inherit', family symbol,
;; `auto'/`light'/`dark'/`sepia', or `(:family ... :appearance ...)') reactively.
;;
;; Function: etaf-select-theme (&optional app)
;;;###autoload (autoload 'etaf-select-theme "lisp/etaf-dual-theme" nil t)
;; Interactively switch global `etaf-theme-family' / appearance or the
;; current application's `<app>-theme' (detected automatically via `etaf-app-id').
;;
;; Function: etaf-dual-theme-palette (&rest options)
;;;###autoload (autoload 'etaf-dual-theme-palette "lisp/etaf-dual-theme" nil nil)
;; Return the complete 35+ role semantic palette plist for `:app' or explicit
;; `:family' / `:appearance', merging two-tier `:derive' domain tokens with
;; explicit seed precedence and reactive host/frame appearance tracking.
;;
;; Function: etaf-dual-theme-ref (&rest options)
;;;###autoload (autoload 'etaf-dual-theme-ref "lisp/etaf-dual-theme" nil nil)
;; Return a reactive `etaf-computed' holding catalog Theme tokens from
;; `etaf-dual-theme-palette', accepting `:app', `:derive', `:family-ref',
;; `:appearance-ref', `:family', `:appearance', `:frame', `:overrides',
;; `:transform' and `:name'.
;;
;; Component: etaf-tile-grid (&key rows columns cell-width cell-height cell-background cell-color cell-text cell-label cell-image cell-ref on-cell-press on-cell-focus)
;; Parameters:
;; :rows, :columns — Required positive integers. Grid dimensions in cells.
;; :cell-width, :cell-height — Positive integers; defaults 2 character columns and 1 text line per cell.
;; :cell-background, :cell-color — Optional pure functions (row column) returning color/Theme token/nil; default nil (inherit).
;; :cell-text — Optional pure function (row column) returning one line fitting :cell-width; default nil (space).
;; :cell-label — Optional pure function (row column) returning an accessible string; default nil ("Cell r,c").
;; :cell-image — Optional pure function (row column) returning local image path/descriptor/nil; default nil (use text).
;; :cell-ref — Optional pure function (row column) returning distinct supported Host references; default nil (instance-local identities).
;; :on-cell-press, :on-cell-focus — Optional functions (row column), both zero-based; default nil. Activation or focus notification, not data accessors.
;;
;; Render ROWS by COLUMNS fixed cells with stable coordinate identities.
;; Dimensions, CELL-WIDTH (character columns, default 2) and CELL-HEIGHT
;; (text lines, default 1) are positive integers.
;; Cell dimensions remain fixed when the containing viewport changes.
;; Optional callbacks take zero-based ROW and COLUMN. CELL-BACKGROUND returns
;; a color or nil; CELL-COLOR supplies the foreground color (nil inherits).
;; Both color callbacks may return deferred Theme tokens.
;; CELL-TEXT returns one line fitting CELL-WIDTH (default space).
;; CELL-IMAGE returns a local file path, an Emacs image descriptor (including
;; generated SVG) or nil. An image fills the fixed cell via ETAF's image Host;
;; nil uses CELL-TEXT instead. Supply aspect-correct sources and CELL-LABEL
;; for media; source decoding failures use the image Host's placeholder.
;; CELL-LABEL returns a string for accessibility and help (default "Cell r,c").
;; Read caller refs inside those callbacks to retain property/text boundaries.
;; ON-CELL-PRESS handles keyboard and mouse activation. Without it cells are
;; read-only. ON-CELL-FOCUS reports ROW/COLUMN when focus enters a cell, so
;; callers can paint a media focus indicator without another focus model.
;; CELL-REF returns a distinct supported Host reference per cell;
;; omitted references are instance-local. Caller owns data and lifecycle;
;; the grid does not run timers or maintain a second selection/board state.
;; Invalid dimensions, callbacks or text signal etaf-component-call-error.
;; Use (etaf-view (etaf-tile-grid :rows 8 :columns 12 ...)).
;;
;; Component: etaf-svg-stage (&key rows columns cell-width cell-height tile-width tile-height cell-svg sprites cell-text cell-background cell-color cell-label cell-ref on-cell-press on-cell-focus graphic)
;; Parameters:
;; :rows, :columns — Required positive integers. Grid dimensions in cells.
;; :cell-width, :cell-height — Positive integers; defaults 2 character columns and 1 text line per cell.
;; :tile-width, :tile-height — Optional positive integer pixel dimensions per tile; nil derives from cell size (8px/ch, 16px/lh).
;; :cell-svg — Required pure function (row column tile-width tile-height) returning SVG inner markup in stage coordinates.
;; :sprites — Optional sprite list, reactive source or zero-argument function returning plists (:x :y :width :height :markup) in stage pixel coordinates.
;; :cell-text, :cell-background, :cell-color, :cell-label, :cell-ref, :on-cell-press, :on-cell-focus — Optional tile-grid coordinate callbacks; text and color callbacks serve text terminals.
;; :graphic — Optional auto (default), t or nil. Selects SVG tile rendering or text fallback.
;;
;; Render a fixed tiled SVG stage with dirty-tile sprite compositing over
;; `etaf-tile-grid'.  Each cell clips the shared stage coordinate space with
;; its own viewBox `(col*tw row*th tw th)'; only tiles whose rectangle overlaps
;; a sprite's bounding box rebuild their image descriptor when the sprite moves,
;; while untouched tiles reuse cached descriptors.  On text displays (or when
;; `:graphic' is nil), the stage falls back cleanly to `:cell-text' and cell
;; colors without changing layout or grid navigation.
;; Invalid dimensions, callbacks or sprite records signal `etaf-component-call-error'.
;; Use (etaf-view (etaf-svg-stage :rows 4 :columns 4 :cell-svg ... :sprites ...)).
;;
;; Component: etaf-text-grid (&key rows columns row-text row-ref label height ref on-scroll)
;; Parameters:
;; :rows, :columns — Required positive integers. Text line count and character-column capacity per line.
;; :row-text — Required pure function (zero-based-row) returning a single-line string fitting :columns; short strings are padded.
;; :row-ref — Optional pure function (zero-based-row) returning distinct Text Host references; default nil (no row references).
;; :label — String; default "Text grid". Accessible name of this read-only surface.
;; :height — Optional positive integer; default nil (every row shows). Lines shown in a scrolling viewport.
;; :ref — Optional Host reference of the surface; default instance-local. Target of etaf-scroll-to, etaf-scroll-by and etaf-scroll-offset.
;; :on-scroll — Optional function (first-visible-row); default nil. Called after the viewport moves.
;;
;; Display ROWS fixed text lines, each COLUMNS character columns wide.
;; Dimensions are positive integers. ROW-TEXT is a required callback receiving
;; the zero-based row; return a single-line string whose display width fits
;; COLUMNS. Short rows are padded with spaces. Read refs inside the callback to
;; update individual rows; each row keeps a stable identity. ROW-REF optionally
;; returns distinct Text Host references for retained content updates. Those
;; updates must also fit and pad to COLUMNS; keep the callback's state in sync.
;; LABEL names the read-only surface (default "Text grid"). The component has
;; no focus targets, input handling, timers or terminal escape interpretation.
;; Use monospaced text; wide characters occupy their Emacs display width.
;; With HEIGHT the surface shows HEIGHT lines that scroll, and it builds only
;; the rows near that viewport while spacers stand for the rest: mounting,
;; scrolling and repainting the viewport cost the same for any number of rows,
;; and ROW-TEXT runs only for built rows. The wheel, the scroll keys and
;; etaf-scroll-to/etaf-scroll-by on REF move the viewport; etaf-scroll-offset
;; and ON-SCROLL report the first visible row. Shrinking ROWS below the
;; viewport clamps it to the last rows. To scroll columns, keep the first
;; column in a ref that ROW-TEXT reads. Without HEIGHT every row is built.
;; Invalid dimensions, callbacks or row content signal etaf-component-call-error.
;; Use (etaf-view (etaf-text-grid :rows 24 :columns 80 :row-text read-row)), or
;; (etaf-text-grid :rows 1000000 :columns 80 :height 30 :ref 'log
;;                 :row-text read-row) for a long scrolling surface.
;;
;; Function: etaf-editor-mode (&optional arg)
;;;###autoload (autoload 'etaf-editor-mode "lisp/etaf-editor" nil t)
;; Enable or disable native editing behavior in a caller-owned UI buffer.
;; The mode preserves text, the major-mode keymap, undo, selection and CAPF.
;; It owns an empty hint and edit observation, not window layout or transport.
;; No minibuffer is opened. Disabling removes its overlay/hooks, never text.
;; Framework/native-pane integrations configure it through the functions below.
;; This behavior is not yet a layout-mounted Input/Textarea Component.
;;
;; Function: etaf-editor-configure (&key (placeholder nil placeholder-p) (placeholder-face nil face-p) (on-change nil callback-p))
;;;###autoload (autoload 'etaf-editor-configure "lisp/etaf-editor" nil nil)
;; Configure the current editor's hint string, face and edit observer.
;; Enable etaf-editor-mode first. Omitted fields retain existing values;
;; explicit nil ON-CHANGE detaches it. The observer receives the buffer after
;; text changes and must not edit it. Errors propagate without erasing text.
;; Configuration and point movement produce no edit notifications.
;;
;; Function: etaf-editor-value (&optional buffer)
;;;###autoload (autoload 'etaf-editor-value "lisp/etaf-editor" nil nil)
;; Return a detached, property-free, widened text value without changing edit
;; state. BUFFER defaults to current and must have the editor behavior enabled.
;;
;; Function: etaf-editor-replace (buffer text &optional expected-tick)
;;;###autoload (autoload 'etaf-editor-replace "lisp/etaf-editor" nil nil)
;; Replace native editor text, preserving markers where possible and making
;; one undoable replacement. Return t if accepted; nil on a stale optional
;; buffer-chars-modified-tick. Equal text changes nothing and emits no callback.
;; Applications, not this behavior, decide when a reply permits replacement.
;; Explicit updates may change read-only text. Invalid/stale handles and
;; reentrant replacement signal user-error; observer errors leave accepted
;; text intact. Native hooks still run, and this mode observes the final value.
;;
;; Function: etaf-text-input-begin (runtime ref)
;;;###autoload (autoload 'etaf-text-input-begin "lisp/etaf-field" nil nil)
;; Begin native editing of mounted text input REF in RUNTIME and return it, or
;; nil when REF is unknown, disabled, read-only or already editing. Activation
;; calls this from the field's own callback; call it directly to focus a
;; composer or open a grid cell. Beginning another field first leaves the
;; previous one, keeping its text. Other publications continue while editing.
;;
;; Function: etaf-text-input-end (&optional how)
;;;###autoload (autoload 'etaf-text-input-end "lisp/etaf-field" nil nil)
;; Finish the active text input and return its user text, or nil when none is
;; active. HOW nil submits: the text stays the value and :on-submit receives
;; it. HOW `blur' leaves the field keeping its text, without callbacks. Any
;; other HOW cancels: the value captured at activation is restored through
;; the change callback and :on-cancel receives the abandoned text. The session
;; is released even when a callback signals; the signal then propagates.
;;
;; Function: etaf-text-input-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-text-input-active-p "lisp/etaf-field" nil nil)
;; Return the text input currently editing in RUNTIME, or nil. RUNTIME defaults
;; to the active field's Runtime, so the query works from any buffer.
;;
;; Component: etaf-text-input (&key value bind on-change label placeholder rows width variant disabled read-only submit-on-return on-submit on-cancel on-focus on-blur completion-functions keys hide-label ref)
;; Parameters:
;; :value — String/nil or ref/computed; default nil (empty), unless :bind supplies it.
;; :bind — Optional writable ref; default nil. Non-nil excludes explicit :value and :on-change, even nil.
;; :on-change — Optional function (text); default nil. Receives the whole string after each edit.
;; :label, :placeholder — Strings; defaults "Text" and "". Caption/name and empty-value hint.
;; :rows — Positive integer; default 1. Minimum text lines, not a fixed height.
;; :width — Host length; default stretch. For example (ch 24), not a bare column count.
;; :variant — outlined/plain; default outlined. Framed field or text-only content.
;; :disabled, :read-only, :hide-label — Optional flags; default nil. Disable activation, keep focus without editing, or omit the caption.
;; :submit-on-return — Optional flag; omitted means t for one row, nil otherwise; explicit nil inserts newlines.
;; :on-submit, :on-cancel — Optional functions (text); default nil. Submitted or abandoned session text; cancel restores the activation value.
;; :on-focus — Optional function (); default nil. Runs once when editing starts.
;; :on-blur — Optional function (text); default nil. Runs when editing leaves via blur (Escape, TAB, click outside or buffer switch), not on unmount.
;; :completion-functions — Optional list of CAPF functions (); default nil. Used by native completion.
;; :keys — Optional list of (KEY COMMAND [LABEL]); default nil. Field-local keys must not bind framework-reserved events.
;; :ref — Optional Host reference; nil uses an instance-local field reference.
;;
;; Edit text directly in the application's layout. VALUE/ON-CHANGE or a
;; writable BIND supplies the controlled string; ROWS (default 1) sets the
;; minimum visible lines, so one Component covers single-line inputs and text
;; areas. LABEL defaults to "Text" and HIDE-LABEL omits its muted caption.
;; PLACEHOLDER (default "") shows while the value is empty and never becomes
;; its content. VARIANT `outlined' (default) frames the text in a panel with a
;; hairline border that takes the accent colour while focused, without moving
;; any cell; `plain' draws only the text, for composers inside a styled footer.
;; Optional Theme tokens `:ui-input-padding' (default `((lh 0) (ch 1))'),
;; `:ui-input-radius' (default `(px 0)'), `:ui-input-bg' (falls back to the
;; Theme's `:ui-panel-bg') and `:ui-input-border' (idle one-pixel border color,
;; falls back to `:ui-panel-border') style outlined fields. Focus keeps using
;; `:ui-accent'; plain fields ignore these tokens. Editing shows a bar caret
;; and no other focus decoration.
;; Activation starts a native editing session on the field's value inside the
;; application layout: every keystroke reflows only the field, which grows
;; with wrapped or added lines while padding and frame stay intact. Native
;; commands, input-method preedit, undo, kill/yank, word and line motion, and
;; mouse caret placement and selection all act on the value alone, with no
;; minibuffer, frame or extra window. Printing keys reach the field even when
;; the application binds them. Return submits when :submit-on-return is
;; non-nil (default for one row) and otherwise inserts a newline;
;; Shift+Return and C-j insert an unindented newline; `etaf-key-edit-submit'
;; (default C-c C-c) and Ctrl+Return submit; `etaf-key-edit-cancel' (default
;; C-c C-k) cancels and restores the activation value;
;; Escape leaves the session keeping its text and Host focus; TAB/backtab leave and move application focus; M-TAB
;; completes. A press or click outside the field leaves it, keeping the text.
;; ON-SUBMIT and ON-CANCEL receive the session text; ON-FOCUS runs without
;; arguments once a session begins, by pointer, keyboard or
;; `etaf-text-input-begin'. READ-ONLY stays focusable
;; without a session; DISABLED also removes activation. COMPLETION-FUNCTIONS
;; configures CAPF during the session and KEYS adds field-local bindings as
;; `(KEY COMMAND [LABEL])', running in the application buffer; KEYS may not
;; bind framework-reserved keys (Escape, Tab, `?', the arrows, `M-g', `C-g')
;; and such a value signals `etaf-component-call-error' during validation,
;; with direction behavior left to `:on-direction'. Other application changes
;; publish while editing. Invalid props signal contextual `etaf-view-error'.
;; Use inside (etaf-view (etaf-text-input ...)); companion functions above drive
;; it programmatically.
;;
;; Component: etaf-drop-zone (&key side lines cols rows label ratio accent ref)
;; Parameters:
;; :side — nil, `top', `bottom', `left', `right' or `center'; default nil (paint :lines plainly).
;; :lines — Required list of strings holding the pane's text lines.
;; :cols, :rows — Required positive integer cell width and row count of the pane.
;; :label — Optional string naming the dragged thing; default nil.
;; :ratio — Number between 0 and 1 giving the preview's share of the pane; default 0.5.
;; :accent — Optional colour string overriding the preview ink; default the warning ink.
;; :ref — Optional Host reference; default nil.
;;
;; Render LINES as a pane with a drop preview on SIDE.  With SIDE nil the
;; lines are painted unchanged.  The preview occupies RATIO of the pane,
;; names LABEL on its dashed rule and keeps the pane's own text inside it,
;; so nothing moves again when the pointer lets go.
;;
;; Function: etaf-svg-rect (x y width height &rest attributes)
;;;###autoload (autoload 'etaf-svg-rect "lisp/etaf-svg" nil nil)
;; Return SVG markup for a rectangle at X/Y with positive WIDTH and HEIGHT.
;; ATTRIBUTES accept :rx, :ry, :transform and the shared paint family
;; :fill, :stroke, :stroke-width, :stroke-linecap, :stroke-linejoin,
;; :stroke-dasharray and :opacity.
;;
;; Function: etaf-svg-circle (cx cy radius &rest attributes)
;;;###autoload (autoload 'etaf-svg-circle "lisp/etaf-svg" nil nil)
;; Return SVG markup for a circle centred at CX/CY with positive RADIUS.
;; ATTRIBUTES accept :transform and the shared paint family :fill, :stroke,
;; :stroke-width, :stroke-linecap, :stroke-linejoin, :stroke-dasharray and
;; :opacity.
;;
;; Function: etaf-svg-line (x1 y1 x2 y2 &rest attributes)
;;;###autoload (autoload 'etaf-svg-line "lisp/etaf-svg" nil nil)
;; Return SVG markup for a line from X1/Y1 to X2/Y2. ATTRIBUTES accept
;; :stroke, :stroke-width, :stroke-linecap, :stroke-linejoin,
;; :stroke-dasharray and :opacity.
;;
;; Function: etaf-svg-path (d &rest attributes)
;;;###autoload (autoload 'etaf-svg-path "lisp/etaf-svg" nil nil)
;; Return SVG markup for path data D, a nonempty string. ATTRIBUTES accept
;; :fill :stroke :stroke-width :stroke-linecap :stroke-linejoin
;; :stroke-dasharray :opacity.
;;
;; Function: etaf-svg-text (x y text &rest attributes)
;;;###autoload (autoload 'etaf-svg-text "lisp/etaf-svg" nil nil)
;; Return SVG markup for single-line TEXT anchored at X/Y; its content is XML
;; escaped. ATTRIBUTES accept :font-family :font-size :font-weight
;; :text-anchor :dominant-baseline :fill :stroke :stroke-width :opacity.
;;
;; Function: etaf-svg-group (children &rest attributes)
;;;###autoload (autoload 'etaf-svg-group "lisp/etaf-svg" nil nil)
;; Return SVG markup for group CHILDREN sharing ATTRIBUTES.
;;
;; Function: etaf-svg-image (body width height viewbox &optional preserve-aspect-ratio)
;;;###autoload (autoload 'etaf-svg-image "lisp/etaf-svg" nil nil)
;; Return an (image :type svg :data STRING) descriptor showing scene BODY in a
;; WIDTH by HEIGHT pixel box over viewbox (X Y WIDTH HEIGHT). Callers compose
;; BODY from the element helpers above and pass the result to an image source
;; or image Host, such as `etaf-tile-grid' :cell-image. PRESERVE-ASPECT-RATIO
;; is nil (SVG default centring) or `none' (scale the complete scene to the
;; box). Keep a text fallback for terminal frames; Ebox draws one image per
;; displayed row, so slice per cell only where each cell owns its own target
;; and slice once per block row for passive artwork. Cache a composed scene
;; with its state key and clear the cache at a fixed bound.
;; All element helpers validate geometry and attribute keys, escape text and
;; attribute values, format numbers identically, and omit nil values;
;; invalid input signals `etaf-svg-error'.
;;
;; Error: etaf-svg-error
;; Invalid input to the etaf-ui-svg scene helpers
;; Catch this condition with condition-case; invalid scenes produce no markup.
;;
;; Component: etaf-canvas (&key columns rows background corner-radius opacity transparent z-index pan zoom key-mode draw on-frame fps on-ready on-click on-hover on-drag on-wheel on-key fallback-text backend id ref class)
;; Parameters:
;; :columns, :rows — Optional positive integers; nil uses 60 x 18 character cells.
;; :background — Optional color string or reactive source; nil uses Theme `:ui-panel-bg'.
;; :corner-radius — Optional logical pixel corner radius; nil uses 0.
;; :opacity — Optional float in 0.0..1.0; nil uses 1.0.
;; :transparent — Optional flag enabling per-pixel alpha compositing; default nil.
;; :z-index — Optional integer stacking order; nil uses 0.
;; :pan, :zoom — Optional flags enabling built-in drag-to-pan and wheel/pinch zoom; default nil.
;; :key-mode — Optional keyboard routing (`emacs' default, or `raw' for games).
;; :draw — Optional `egfx-draw' item list, reactive source, or `(w h)' builder function; default nil.
;; :on-frame — Optional 60 FPS frame callback `(canvas elapsed dt)' or reactive source; default nil.
;; :fps — Optional positive frame-rate cap for `:on-frame'; nil uses 60.
;; :on-ready — Optional callback `(canvas)' invoked once the `egfx-canvas' mounts; default nil.
;; :on-click, :on-hover, :on-drag, :on-wheel, :on-key — Optional 1-arg `(event)' callbacks; default nil.
;; :fallback-text — Optional string or reactive source displayed when GPU presentation is unavailable; default nil.
;; :backend — Optional `egfx' backend symbol (`auto', `gpu', `mock', etc.); nil uses `auto'.
;; :id, :ref, :class — Optional Host identity, reference and extra classes; default nil.
;;
;; Embed a pure-Elisp hardware-accelerated `egfx-canvas' inside an ETAF layout
;; with partial-scroll clipping, modal occlusion snapshots, floating-panel
;; hole-punching, and graceful text fallback.
;;
;; --- Application Shell (Lifecycle, Registry, Panes, Activities, Palette, Jump, Help) ---
;; Function: etaf-app-open (name view &key app state on-fit on-close background foreground (cursor nil) mode-line (display t) mount-options meta renderer)
;;;###autoload (autoload 'etaf-app-open "lisp/etaf-app" nil nil)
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
;; repaint when they change.  CURSOR (nil by default so applications start in
;; cursorless navigation state until selectable text is clicked or an input is
;; activated; pass `inherit' to preserve the buffer's existing cursor) sets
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
;;;###autoload (autoload 'etaf-app-close "lisp/etaf-app" nil t)
;; Close the application in BUFFER-OR-NAME, by default the current buffer.
;; Run its close function, unmount its View and kill the buffer; return t.
;; A buffer without an open application signals `user-error'.  A close
;; function error propagates after the buffer is gone; killing the buffer
;; directly reports that error as a message instead.
;;
;; Function: etaf-app-state (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-app-state "lisp/etaf-app" nil nil)
;; Return the STATE given to `etaf-app-open' for the open application in
;; BUFFER-OR-NAME (default the current buffer), or nil.  Commands use it to
;; find their application from the buffer they run in; the close function
;; still sees it.
;;
;; Function: etaf-app-buffer (name)
;;;###autoload (autoload 'etaf-app-buffer "lisp/etaf-app" nil nil)
;; Return the buffer of the open application NAME, or nil.  An entry command
;; that should reselect an open application instead of reopening it checks
;; this first.
;;
;; Function: etaf-app-id (&optional buffer-or-name)
;;;###autoload (autoload 'etaf-app-id "lisp/etaf-app" nil nil)
;; Return the application ID symbol of the open application in BUFFER-OR-NAME
;; (default the current buffer), or nil when unbound.
;;
;; Hook: etaf-app-register-functions
;; Abnormal hook run as `(FN ID MANIFEST)' whenever `etaf-app-register'
;; registers or updates an application manifest, enabling layers such as
;; `etaf-ui' to provision per-application theme options automatically.
;;
;; Function: etaf-app-register (id &rest spec)
;;;###autoload (autoload 'etaf-app-register "lisp/etaf-app" nil nil)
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
;;;###autoload (autoload 'etaf-app-unregister "lisp/etaf-app" nil nil)
;; Remove registered ETAF application ID from the registry and return t if it
;; existed, or nil otherwise.
;;
;; Function: etaf-app-get (id)
;;;###autoload (autoload 'etaf-app-get "lisp/etaf-app" nil nil)
;; Return a detached manifest plist for registered application ID, or nil.
;;
;; Function: etaf-app-list (&optional host category)
;;;###autoload (autoload 'etaf-app-list "lisp/etaf-app" nil nil)
;; Return detached manifests of registered ETAF applications sorted by ID,
;; optionally filtered by HOST (`buffer', `desktop', `panel' or `pip') and/or
;; CATEGORY (`media', `reading', `productivity', `communication', `game',
;; `system', `utility' or `other').
;;
;; Function: etaf-help (&optional runtime)
;;;###autoload (autoload 'etaf-help "lisp/etaf-help" nil t)
;; Open read-only keyboard help as a modal inside RUNTIME's existing buffer.
;; Reflects the active composed keymap stack and restores focus and scroll
;; position on `Escape' or `C-g'.
;;
;; Function: etaf-help-close (&optional runtime)
;;;###autoload (autoload 'etaf-help-close "lisp/etaf-help" nil t)
;; Close RUNTIME's help and restore its surviving focus and window start.
;;
;; Function: etaf-help-data (&optional runtime)
;;;###autoload (autoload 'etaf-help-data "lisp/etaf-help" nil nil)
;; Return a defensive read-only snapshot reflected from RUNTIME's keymap stack.
;;
;; Variable: etaf-help-view-function
;; Function of DATA and CLOSE returning a root-layer modal help View
;; (defaults to rendering `etaf-key-help'), or nil for the built-in fallback.
;;
;; Function: etaf-palette (&optional runtime)
;;;###autoload (autoload 'etaf-palette "lisp/etaf-keys-palette" nil t)
;; Choose and run an active keymap command, pane jump, extension action or
;; control of mounted RUNTIME by name.
;;
;; Function: etaf-action-menu (title actions &optional runtime target-ref)
;;;###autoload (autoload 'etaf-action-menu "lisp/etaf-keys-palette" nil nil)
;; Open a compact single-key mnemonic action menu with TITLE and ACTIONS
;; (`(KEY LABEL COMMAND [:danger BOOL])' entries).
;;
;; Function: etaf-action-menu-close (&optional runtime)
;;;###autoload (autoload 'etaf-action-menu-close "lisp/etaf-keys-palette" nil t)
;; Close any active `etaf-action-menu' on RUNTIME.
;;
;; Function: etaf-active-pane (&optional runtime)
;;;###autoload (autoload 'etaf-active-pane "lisp/etaf-pane" nil nil)
;; Return the active `:pane' `:id' symbol in mounted RUNTIME, or nil.
;;
;; Function: etaf-pane-focus (pane-id &optional runtime)
;;;###autoload (autoload 'etaf-pane-focus "lisp/etaf-pane" nil t)
;; Focus PANE-ID's effective entry in mounted RUNTIME and return its Host ref.
;;
;; Function: etaf-pane-next (&optional runtime)
;;;###autoload (autoload 'etaf-pane-next "lisp/etaf-pane" nil t)
;; Cycle focus to the next visible workspace `:pane' in mounted RUNTIME.
;;
;; Function: etaf-pane-previous (&optional runtime)
;;;###autoload (autoload 'etaf-pane-previous "lisp/etaf-pane" nil t)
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
;;;###autoload (autoload 'etaf-item-actions-open "lisp/etaf-keys-palette" nil nil)
;; Compatibility entry forwarding `:item-actions' on HOST-REF to `etaf-action-menu'.
;;
;; Function: etaf-item-actions-open-current (&optional runtime)
;;;###autoload (autoload 'etaf-item-actions-open-current "lisp/etaf-keys-palette" nil t)
;; Compatibility entry opening `:item-actions' on the nearest focused Host.
;;
;; Function: etaf-item-actions-close (&optional runtime restore-focus)
;;;###autoload (autoload 'etaf-item-actions-close "lisp/etaf-keys-palette" nil nil)
;; Compatibility entry closing any active item action menu on RUNTIME.
;;
;; Function: etaf-item-actions-active-target (&optional runtime)
;;;###autoload (autoload 'etaf-item-actions-active-target "lisp/etaf-keys-palette" nil nil)
;; Compatibility entry returning the active action-menu target Host ref.
;;
;; Function: etaf-item-actions-trigger (key-or-digit &optional runtime)
;;;###autoload (autoload 'etaf-item-actions-trigger "lisp/etaf-keys-palette" nil nil)
;; Compatibility entry triggering KEY-OR-DIGIT in RUNTIME's active action menu.
;;
;; Function: etaf-quick-jump (&optional pane-only runtime)
;;;###autoload (autoload 'etaf-quick-jump "lisp/etaf-jump" nil t)
;; Show prefix-free quick-jump hints on visible controls in mounted RUNTIME.
;;
;; Function: etaf-quick-jump-input (keys &optional runtime)
;;;###autoload (autoload 'etaf-quick-jump-input "lisp/etaf-jump" nil nil)
;; Feed hint letter string KEYS into RUNTIME's active quick-jump session.
;;
;; Function: etaf-quick-jump-cancel (&optional runtime)
;;;###autoload (autoload 'etaf-quick-jump-cancel "lisp/etaf-jump" nil t)
;; Cancel any active quick-jump hint overlay on mounted RUNTIME.
;;
;; Function: etaf-caret-enter (&optional runtime pane position)
;;;###autoload (autoload 'etaf-caret-enter "lisp/etaf-jump" nil nil)
;; Enter read-only Emacs text cursor (`caret') state on mounted RUNTIME,
;; locking motion and selection to PANE and placing point at POSITION.
;;
;; Function: etaf-caret-exit (&optional runtime)
;;;###autoload (autoload 'etaf-caret-exit "lisp/etaf-jump" nil nil)
;; Exit read-only text cursor (`caret') state on RUNTIME back to `navigation'.
;;
;; Function: etaf-caret-toggle (&optional runtime)
;;;###autoload (autoload 'etaf-caret-toggle "lisp/etaf-jump" nil t)
;; Toggle read-only Emacs text cursor (`caret') state on mounted RUNTIME.
;;
;; Function: etaf-caret-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-caret-active-p "lisp/etaf-jump" nil nil)
;; Return non-nil while read-only text cursor (`caret') state is active on RUNTIME.
;;
;; Function: etaf-keys-effective-bindings (&optional runtime)
;;;###autoload (autoload 'etaf-keys-effective-bindings "lisp/etaf-keys-palette" nil nil)
;; Return the reflected effective binding table for mounted RUNTIME.
;;
;; Function: etaf-keys-check-conflict (key &optional runtime)
;;;###autoload (autoload 'etaf-keys-check-conflict "lisp/etaf-keys-palette" nil nil)
;; Check whether KEY conflicts with reserved interrupts or RUNTIME's active maps.
;;
;; Function: etaf-activity-publish (id plist)
;;;###autoload (autoload 'etaf-activity-publish "lisp/etaf-activity" nil nil)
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
;;;###autoload (autoload 'etaf-activity-remove "lisp/etaf-activity" nil nil)
;; Remove live cross-application activity ID and return non-nil if it existed.
;;
;; Function: etaf-activity-get (id)
;;;###autoload (autoload 'etaf-activity-get "lisp/etaf-activity" nil nil)
;; Return a detached copy of live cross-application activity ID, or nil.
;;
;; Function: etaf-activity-list (&optional kind)
;;;###autoload (autoload 'etaf-activity-list "lisp/etaf-activity" nil nil)
;; Return ordered detached snapshots of live activities, optionally for KIND.
;; Active activities precede paused and idle ones; ties break by descending
;; `:priority' and newest `:updated-at'.  Signals `etaf-runtime-error' on an
;; unknown KIND.
;;
;; Function: etaf-activity-ref ()
;;;###autoload (autoload 'etaf-activity-ref "lisp/etaf-activity" nil nil)
;; Return the shared reactive ref holding ordered live activity snapshots.
;; Shells subscribe to this ref instead of polling applications.
;;
;; Function: etaf-activity-invoke (id action-id)
;;;###autoload (autoload 'etaf-activity-invoke "lisp/etaf-activity" nil nil)
;; Invoke ACTION-ID (or `open') declared on live activity ID.
;; Signals `etaf-runtime-error' when ID or ACTION-ID is not registered.
;;
;; Hook: etaf-activity-change-functions
;; Hook run with `(EVENT ID ENTRY)' when live activities change.
;; EVENT is `publish' or `remove'; ENTRY is a detached plist or nil.
;; Individual observer errors are isolated.
;;
;; Function: etaf-notify (title &key id app detail (variant 'info) (ttl 5.0) group actions)
;;;###autoload (autoload 'etaf-notify "lisp/etaf-activity" nil nil)
;; Publish notification TITLE to ETAF shell consumers and return a detached entry.
;; VARIANT is `info', `success', `warning' or `danger'; TTL is nonnegative
;; seconds (0 disables auto-collapse).  When GROUP matches an existing entry,
;; replaces it in place with an incremented `:count'.  Falls back to `message'
;; when `etaf-notify-functions' has no observers.
;;
;; Function: etaf-notify-dismiss (&optional id)
;;;###autoload (autoload 'etaf-notify-dismiss "lisp/etaf-activity" nil nil)
;; Dismiss notification ID (or the newest entry when nil) and return remaining list.
;;
;; Function: etaf-notify-clear ()
;;;###autoload (autoload 'etaf-notify-clear "lisp/etaf-activity" nil nil)
;; Clear all stored ETAF notifications and return nil.
;;
;; Function: etaf-notify-list ()
;;;###autoload (autoload 'etaf-notify-list "lisp/etaf-activity" nil nil)
;; Return detached list of stored ETAF notifications, newest first.
;;
;; Function: etaf-notify-ref ()
;;;###autoload (autoload 'etaf-notify-ref "lisp/etaf-activity" nil nil)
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
;; viewports clip deliberately without shrinking the font.  `etaf-help' uses this built-in
;; headless dialog automatically unless the caller sets
;; `etaf-help-view-function'.  Applications need no help state
;; or extra mount.  Compose directly as (etaf-key-help :data snapshot
;; :on-close close) when owning a separate controlled dialog lifecycle.
;;
;; --- Child-Frame Portal Host (Floating Panels & Modals) ---
;; Function: etaf-posframe-show (view &rest options)
;;;###autoload (autoload 'etaf-posframe-show "lisp/etaf-posframe-panel" nil nil)
;; Show VIEW in a floating panel and return the panel.  VIEW is a View or a
;; zero-argument function returning one; it is mounted fresh for this panel and
;; receives its own Runtime.  The panel follows the current buffer at call time.
;; OPTIONS is a plist:
;;
;;   :at         Placement.  An anchor (`frame-top-right', `window-center',
;;               `point' ...), `(ANCHOR ROWS COLS)' to shift an anchor by
;;               character cells (negative rows go up and columns left),
;;               `(cells ROW COL)' for a character cell of the current window,
;;               `(pixels X . Y)' for frame pixels, or a posframe poshandler.
;;               Default 'point.
;;   :stack      With an anchor `:at', place the panel against the live panels
;;               at that anchor: directly below the lowest one it meets, or
;;               above the highest from a bottom anchor, in a column to the
;;               left only when the frame has no room.  Default nil.
;;   :width      Content columns, default `etaf-posframe-default-width', or
;;               `(fraction 0.5)' for half the parent frame's width.  Clamped
;;               to the parent frame; a frame resized from outside becomes the
;;               width instead and the View re-lays out at it.
;;   :height     Row budget, default `etaf-posframe-default-max-height', or
;;               `(fraction 0.5)' for half the parent frame's height.  Taller
;;               content clips; a frame resized from outside becomes the budget.
;;   :fill-height  Keep the frame at the row budget instead of shrinking to the
;;               content, so an application with a fixed-size board fills the
;;               stage it asked for.
;;   :resizable  Which edges accept a resize, default t: the user or a caller
;;               may change the frame from any edge.  Nil refuses them and puts
;;               the frame back where it was; a list of `left', `right', `top'
;;               and `bottom'
;;               accepts only the edges it names.  A width change that also
;;               moved the frame counts as its left edge, otherwise as the
;;               right one, and a height change reads the same way as `top' or
;;               `bottom'.  The panel's own fit to its content is not a resize,
;;               so a `nil' panel still shrinks to short content.
;;   :title      Title-bar text.  Omitting it omits the header line; with
;;               `:draggable' t a headerless panel can still be moved by
;;               dragging its body via `etaf-posframe-drag'.
;;   :draggable  Move the panel by dragging its title bar, or by dragging its
;;               body via `etaf-posframe-drag' when `:title' is omitted.
;;   :focusable  Let the panel take the keyboard, so its View's `:keys', text
;;               inputs and buttons receive input.  Default nil.  Clicking any
;;               part of a panel raises it above the other panels either way.
;;   :focus-on-open  Select the panel on open, default `:focusable'.  Nil on a
;;               focusable panel leaves it unfocused until it is clicked.
;;   :auto-hide  Default t for passive (`:focusable' nil) panels and nil for
;;               `:focusable' t panels.  nil keeps the panel until it is
;;               closed; t hides it when the user works elsewhere, so a preview
;;               disappears as soon as the pointer or keyboard moves on; a
;;               number hides it after that many seconds.
;;   :theme      `auto' (default) follows the Emacs theme; `light' or `dark'
;;               pin the panel to that palette; a Theme plist (or a ref) uses
;;               that palette as it is.  An application that declares its own
;;               surface with `etaf-surface-declare' paints the panel from that
;;               palette and brings its own mode switch, so `:theme' applies to
;;               the panels whose content does not.
;;   :border     Plist `(:width W :color C :focus F :hover H)' for the frame
;;               border: W pixels 0..19, and the resting, focused and hovered
;;               colours.  Defaults: `etaf-posframe-border-width', the Theme's
;;               panel border, and its accent mixed into the panel surface
;;               with `etaf-posframe-border-focus-strength' or
;;               `etaf-posframe-border-hover-strength'.  A text terminal draws
;;               one border cell in the terminal's colours, whatever W and the
;;               colours ask for.
;;   :key        Identity of the panel.  Showing a View with a key that is
;;               already live replaces that panel; different keys keep their
;;               own frame, Runtime and position.
;;   :scrollable When non-nil (default), the panel buffer may scroll when its
;;               content exceeds the window.  Nil locks the viewport at the top
;;               and swallows wheel and scroll commands so fixed popovers never
;;               scroll accidentally.
;;   :on-escape  Optional function called with `(PANEL)' when `ESC' runs
;;               outside any inner modal/dismiss scope instead of hiding it.
;;               Native `C-g' stays unbound.
;;   :on-blur    Optional function called with `(PANEL)' when input focus
;;               leaves the panel for another frame.
;;   :on-move    Optional function called with `(X Y PANEL)' after the user
;;               drags the panel to a new position.
;;
;; Signal `etaf-posframe-error' for an unknown option, an invalid anchor or a
;; display that cannot show child frames.  A failed show unmounts the View and
;; deletes the frame before the error is re-signaled.
;;
;; Function: etaf-posframe-reshape (panel &rest options)
;;;###autoload (autoload 'etaf-posframe-reshape "lisp/etaf-posframe-panel" nil nil)
;; Update a live PANEL in place without recreating its frame or unmounting its
;; View.  OPTIONS accepts `:width', `:height', `:at', `:theme', `:border',
;; `:fill-height' and `:focus-on-open'.  Resizes, re-lays out and re-anchors
;; the existing child frame smoothly around its anchor or pinned position.
;; Return PANEL when live, or nil.
;;
;; Function: etaf-posframe-focus (panel)
;;;###autoload (autoload 'etaf-posframe-focus "lisp/etaf-posframe-panel" nil nil)
;; Give input focus to a live focusable PANEL, remembering the parent frame so
;; hiding or unfocusing returns focus cleanly.  Return PANEL when focused.
;;
;; Function: etaf-posframe-unfocus (panel)
;;;###autoload (autoload 'etaf-posframe-unfocus "lisp/etaf-posframe-panel" nil nil)
;; Return input focus from a live PANEL back to its remembered host frame
;; without hiding PANEL.  Return non-nil when focus was restored.
;;
;; Function: etaf-posframe-drag (panel &optional on-done)
;;;###autoload (autoload 'etaf-posframe-drag "lisp/etaf-posframe-layout" nil nil)
;; Drag a live PANEL interactively with the mouse pointer, keeping it clamped
;; inside its parent frame.  Works on headerless panels without `:title'.  Only
;; a real drag pins the moved position and calls ON-DONE with `(X Y PANEL)'.
;;
;; Function: etaf-posframe-hide (&optional panel)
;;;###autoload (autoload 'etaf-posframe-hide "lisp/etaf-posframe-panel" nil t)
;; Hide PANEL and release its Runtime, timer and frame.  PANEL defaults to the
;; newest panel of the current buffer, which is what the panel's own keys call.
;; Other panels stay open.  Return non-nil when a live panel was hidden.  Safe
;; to call repeatedly.
;;
;; Function: etaf-posframe-toggle (view &rest options)
;;;###autoload (autoload 'etaf-posframe-toggle "lisp/etaf-posframe-panel" nil nil)
;; Hide the panel of the same `:key', or show VIEW with OPTIONS.  Without `:key'
;; this is the newest panel of the current buffer.  Return the new panel, or nil
;; when it hid one.  This is the entry for a key binding that opens and closes
;; the same panel without touching the others.
;;
;; Function: etaf-posframe-refresh (&optional panel)
;;;###autoload (autoload 'etaf-posframe-refresh "lisp/etaf-posframe-layout" nil t)
;; Schedule PANEL to re-lay out at its frame width and fit the frame to the
;; rendered content.  PANEL defaults to the current buffer's panel.  A frame
;; resized from outside becomes the panel width, so the View reflows and the
;; title bar repaints to the new column count.  The fit is deferred past the
;; current event and render, so it is safe to call from a Button, a timer or a
;; theme callback.  A panel also re-fits automatically when its host frame
;; changes size.  Return non-nil when PANEL is live.
;;
;; Function: etaf-posframe-register-app (id &rest options)
;;;###autoload (autoload 'etaf-posframe-register-app "lisp/etaf-posframe-app" nil nil)
;; Register an ETAF application as a floating panel, so callers open it with one
;; call instead of writing their own command.  ID is a symbol naming the
;; application.  OPTIONS is a plist:
;;
;;   :title      Human name; it is the panel's title-bar text.
;;   :shortcut   Key string that `etaf-posframe-app-prefix' binds to this app.
;;   :create     Function returning a fresh session for the application.
;;   :view       Function taking that session and returning its View.
;;   :require    Feature to load before creating a session.
;;   :keep-alive t hides the panel on close and keeps the session for the next
;;               open, so music or a game continues; nil (default) stops the
;;               application.  `etaf-posframe-app-quit' stops it either way.
;;   :on-stop    Function called with the session when the application stops.
;;   :width, :height, :at, :stack, :focusable, :focus-on-open, :auto-hide,
;;   :theme, :border, :draggable, :resizable
;;               Same meaning as in `etaf-posframe-show'.  Defaults: top-right
;;               anchor, stacked, the default size, focused on open.
;;
;; Registering the same ID again replaces its record and its shortcut.  A closed
;; panel leaves nothing running unless `:keep-alive' is set.  Registration checks
;; ID, `:create' and `:view'; the remaining values are used and checked when the
;; panel opens, so an invalid panel option signals from `etaf-posframe-app'.
;;
;; Function: etaf-posframe-bind-app (id &optional shortcut &rest overrides)
;;;###autoload (autoload 'etaf-posframe-bind-app "lisp/etaf-posframe-app" nil nil)
;; Register application ID from ETAF's `etaf-app-get' registry as a floating
;; panel without repeating `:title', `:create', `:view', `:on-stop' or `:panel'
;; defaults.  Optional SHORTCUT binds a key in `etaf-posframe-app-map'; keyword
;; OVERRIDES replace any manifest panel or lifecycle option.  Signals
;; `etaf-posframe-error' when ID is not registered in `etaf-app' or declares
;; no `:session'.  Return ID.
;;
;; Function: etaf-posframe-bind-apps (specs)
;;;###autoload (autoload 'etaf-posframe-bind-apps "lisp/etaf-posframe-app" nil nil)
;; Bind multiple applications from ETAF's `etaf-app' registry in one call.
;; Each item in SPECS is `ID', `(ID . SHORTCUT)' or `(ID SHORTCUT . OVERRIDES)'.
;; Entries whose ID is not currently registered or declares no `:session' are
;; skipped cleanly.  Return the list of bound application IDs.
;;
;; Function: etaf-posframe-app-quit (id)
;;;###autoload (autoload 'etaf-posframe-app-quit "lisp/etaf-posframe-app" nil t)
;; Stop application ID: hide its panel, call its `:on-stop' with the session and
;; drop the session, so a `:keep-alive' app really exits.
;;
;; Function: etaf-posframe-app (id)
;;;###autoload (autoload 'etaf-posframe-app "lisp/etaf-posframe-app" nil t)
;; Open ID's panel, or close it when it is already open.  Interactively with no
;; ID it prompts among the registered applications.  Opening mounts the whole
;; application, so a repeat within `etaf-posframe-app-repeat-delay' seconds is
;; ignored.
;;
;; Function: etaf-posframe-cycle ()
;;;###autoload (autoload 'etaf-posframe-cycle "lisp/etaf-posframe-app" nil t)
;; Move input focus to the next open panel, and from the last one back to the
;; frame it belongs to.  With no panel focused this focuses the most recent
;; panel.  Bind it to a key to walk between the open applications and the
;; buffer behind them.
;;
;; Function: etaf-posframe-app-prefix ()
;;;###autoload (autoload 'etaf-posframe-app-prefix "lisp/etaf-posframe-app" nil t)
;; Read one key and open the registered application bound to it.  Bind this once,
;; for example to (kbd "C-c p"), and every registration's `:shortcut' works without
;; the caller rebuilding a keymap.  The same prefix carries the panel controls:
;; the arrow keys move the panel, `=' and `-' widen or narrow it, `>' and `<'
;; heighten or shorten it, and `k' forwards the next key to the panel.  The
;; arrow keys stay live after the first press, so one prefix reaches a run of
;; moves.  Those controls are what a text terminal has, because a child frame
;; there takes neither the keyboard nor the mouse.
;;
;; Function: etaf-posframe-move (direction &optional steps panel)
;;;###autoload (autoload 'etaf-posframe-move "lisp/etaf-posframe-app" nil t)
;; Move PANEL STEPS cells in DIRECTION (`left', `right', `up' or `down'; STEPS
;; defaults to `etaf-posframe-move-step', 3) and keep that place through later
;; refreshes.  PANEL defaults to the panel of the selected frame, else the most
;; recent one.  Interactively it prompts for the direction.  Signals
;; `etaf-posframe-error' when no live panel is available.
;;
;; Function: etaf-posframe-resize (axis &optional steps panel)
;;;###autoload (autoload 'etaf-posframe-resize "lisp/etaf-posframe-app" nil t)
;; Change PANEL's size by STEPS cells along AXIS (`wider', `narrower', `taller'
;; or `shorter'; STEPS defaults to `etaf-posframe-resize-step', 1).  The new
;; width and row budget survive later refreshes because the size becomes the
;; panel's `:fill-height' budget.  PANEL defaults as for `etaf-posframe-move'.
;;
;; Function: etaf-posframe-send-key (&optional panel)
;;;###autoload (autoload 'etaf-posframe-send-key "lisp/etaf-posframe-app" nil t)
;; Read one key sequence and run it with PANEL's buffer current.  This reaches
;; the panel's own keys from an ordinary buffer, which is the only route a text
;; terminal has.  A key the View declares runs there; a control that needs the
;; keyboard focus on one row, such as a button reached through Tab, still needs
;; a graphical frame.  Signals `etaf-posframe-error' without a live panel.
;;
;; Variable: etaf-posframe-apps
;; Registered applications as (ID . PLIST) records, in registration order.
;;
;; Variable: etaf-posframe-app-map
;; Keymap with one binding per registered `:shortcut', for callers that prefer to
;; bind the map itself.
;;
;; Function: etaf-posframe-panel-frame (panel)
;;;###autoload (autoload 'etaf-posframe-panel-frame "lisp/etaf-posframe-layout" nil nil)
;; Return PANEL's child frame, or nil when PANEL is not live.
;; Read or compare the frame with this instead of reaching into package
;; internals, for example to place another panel relative to it.
;;
;; Function: etaf-posframe-live-p (panel)
;;;###autoload (autoload 'etaf-posframe-live-p "lisp/etaf-posframe-options" nil nil)
;; Return non-nil while PANEL's frame exists and its Runtime is mounted.
;;
;; Function: etaf-posframe-panels ()
;;;###autoload (autoload 'etaf-posframe-panels "lisp/etaf-posframe-options" nil nil)
;; Return the live panels, most recent first.
;;
;; Function: etaf-posframe-theme (&optional frame mode)
;;;###autoload (autoload 'etaf-posframe-theme "lisp/etaf-posframe-options" nil nil)
;; Return an ETAF UI Theme plist derived from FRAME's default face.
;; MODE `light' or `dark' pins the palette to that mode instead; nil follows
;; FRAME.  Pass it to `etaf-theme-provide' in a Component `:setup' when a panel
;; builds its own boundary.  Panels created by `etaf-posframe-show' already
;; provide it.
;;
;; Variable: etaf-posframe-default-width
;; Columns of a new panel when `:width' is absent.
;;
;; Variable: etaf-posframe-default-max-height
;; Maximum content lines of a new panel when `:height' is absent.
;;
;; Variable: etaf-posframe-move-step
;; Character cells `etaf-posframe-move' moves when it gets no step count, 3.
;; One step is one character, so a graphical frame moves by its character width
;; and height and a terminal by its single cell.
;;
;; Variable: etaf-posframe-resize-step
;; Columns or rows `etaf-posframe-resize' changes when it gets no step count,
;; 1.  Raise it to reach a wanted size in fewer presses.
;;
;; Variable: etaf-posframe-hide-inactive
;; Hide the panels while Emacs is not the active application.  A child frame is
;; a window of its own, so a window manager that lists windows (macOS Mission
;; Control) would offer the panel as a target and clicking it activates Emacs
;; instead of the application behind it.  Hiding is debounced so transient
;; intra-Emacs focus handoffs between parent and child frames never hide a
;; panel mid-focus or mid-click.  Defaults to t on macOS and Linux, and nil on
;; Windows where native `WS_CHILD' frames are clipped to their parent window
;; and never appear in the taskbar or window switcher.  It applies to graphical
;; frames only: a terminal frame is not listed as a window and its panels are
;; always visible.
;;
;; Variable: etaf-posframe-focus-follows-mouse
;; Move the input focus to a panel the mouse pointer rests on, so hovering shows
;; the focused border and a click does not change it.  Default nil; only panels
;; that accept the keyboard are focused.  The hover border needs no option:
;; the panel under the pointer paints its border accent and keeps the keyboard.
;;
;; Variable: etaf-posframe-dark-surface
;; Neutral near-black a dark panel surface sinks toward, `#101214' by default.
;; Dark applications paint a flat near-black surface, so sinking the panel by
;; `etaf-posframe-dark-shade' keeps it in that family instead of lifting the
;; theme colour into a grey card.
;;
;; Variable: etaf-posframe-dark-shade
;; How far a dark panel surface sinks toward `etaf-posframe-dark-surface', 0 to
;; 1, 0.5 by default.
;;
;; Variable: etaf-posframe-surface-lift
;; How far a light panel surface sinks toward black, 0 to 0.5, 0.03 by default.
;; A light panel keeps a faint grey so it still reads as a surface.
;;
;; Variable: etaf-posframe-border-width
;; Frame border width in pixels, 0..19, used when `:border' has no `:width'.
;; Default 1.  A text terminal draws the border in one cell, so a wider request
;; keeps a one-cell border, and the border takes the terminal's default
;; foreground colour because terminal frames have no per-frame border face.
;;
;; Variable: etaf-posframe-border-focus-strength
;; How much of the Theme accent a focused border shows, 0 to 1.  Default 0.6;
;; the border is the panel surface tinted toward the theme's `link' colour, so
;; the panel follows the user's palette.  A panel's `:border' `:focus' colour
;; replaces the tint.
;;
;; Variable: etaf-posframe-border-hover-strength
;; The same for a hovered panel, default 0.3.  Keep it below
;; `etaf-posframe-border-focus-strength' so hovering hints and clicking commits
;; stay distinct; a panel's `:border' `:hover' colour replaces the tint.
;;
;; A panel never enables `track-mouse': Emacs then selects the frame under the
;; pointer whenever it moves, so leaving a panel would take the keyboard with
;; the pointer.  The hover border reads the pointer from a timer instead, and
;; only a click moves the keyboard.
;;
;; Variable: etaf-posframe-app-repeat-delay
;; Seconds during which a repeated app toggle is ignored, 0.3 by default.
;; Opening a panel mounts a whole application, so key repeat would otherwise
;; mount it once per repeat and stall Emacs.
;;
;; Variable: etaf-posframe-panel-keys
;; Fallback keymap installed into focused panel Runtimes through ETAF's key
;; layer (default binds `q' to hide the panel when the View does not claim
;; it).  `ESC' delegates through ETAF's dismiss chain and `C-g' stays native.
;;
;; Error: etaf-posframe-error
;; Signals invalid panel input and unavailable capabilities.
;;

;;; Code:
(defvar etaf--loading nil
  "Non-nil while `etaf.el' is loading Tier-1 or Tier-2 modules.")

(eval-and-compile
  (let ((lisp-dir
         (catch 'found
           (dolist (file (list (bound-and-true-p byte-compile-current-file)
                               (and load-file-name
                                    (not (string-suffix-p ".eln" load-file-name))
                                    load-file-name)
                               (locate-library "etaf")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf.el" dir))
                                (file-exists-p (expand-file-name "etaf.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir)
      (when (and (bound-and-true-p byte-compile-current-file)
                 (equal (file-name-nondirectory byte-compile-current-file)
                        "etaf.el"))
        (let ((pkg-dir (file-name-directory (directory-file-name lisp-dir)))
              (mods '("etaf-reactive" "etaf-context" "etaf-view" "etaf-measure"
                      "etaf-compiler" "etaf-component" "etaf-observer"
                      "etaf-behavior" "etaf-txn" "etaf-host-bridge"
                      "etaf-reconcile" "etaf-presentation" "etaf-error-boundary"
                      "etaf-runtime" "etaf-portal" "etaf-controlled-behavior"
                      "etaf-events" "etaf-keys-core" "etaf-keys-workspace"
                      "etaf-keys" "etaf-pane" "etaf-viewport"
                      "etaf-performance" "etaf-inspect" "etaf-animation"
                      "etaf-async" "etaf-data-source" "etaf-data-controller"
                      "etaf-store" "etaf-process" "etaf-cli-service"
                      "etaf-list-cache" "etaf-db-conn" "etaf-db-schema"
                      "etaf-db-query" "etaf-db-store" "etaf-gpu-backend"
                      "etaf-color" "etaf-host-theme" "etaf-editor" "etaf-field"
                      "etaf-canvas" "etaf-svg" "etaf-tile-grid"
                      "etaf-svg-stage" "etaf-text-grid" "etaf-drop" "etaf-app"
                      "etaf-dual-theme-specs" "etaf-dual-theme" "etaf-activity"
                      "etaf-keys-palette" "etaf-jump" "etaf-help"
                      "etaf-shell-key-help" "etaf-posframe-options"
                      "etaf-posframe-pool" "etaf-posframe-chrome"
                      "etaf-posframe-layout" "etaf-posframe-panel"
                      "etaf-posframe-app" "etaf-posframe-modal"))
              clean-lp stale)
          (dolist (p load-path)
            (unless (and (stringp p)
                         (not (equal (directory-file-name (expand-file-name p))
                                     (directory-file-name lisp-dir)))
                         (string-match-p "/etaf-[0-9][^/]*/lisp/?\\'" p))
              (push p clean-lp)))
          (setq load-path (nreverse clean-lp))
          (dolist (mod mods)
            (when (featurep (intern mod))
              (let ((hist load-history) src)
                (while (and hist (not src))
                  (when (member (cons 'provide (intern mod)) (cdar hist))
                    (setq src (caar hist)))
                  (setq hist (cdr hist)))
                (when (or (null src) (not (file-in-directory-p src pkg-dir)))
                  (setq stale t)))))
          (when stale
            (let ((etaf--loading t))
              (dolist (mod mods)
                (load (expand-file-name (concat mod ".el") lisp-dir) nil t t)))))))))

;;;; Tier 1: Reactive Kernel, View DSL, Compiler, Components, Context & Behaviors

(eval-and-compile
  (let ((etaf--loading t))
    (require 'etaf-reactive)
    (require 'etaf-context)
    (require 'etaf-view)
    (require 'etaf-compiler)
    (require 'etaf-component)))

(defvar etaf-behavior--ensure-keys-function)
(defvar etaf--renderer-loader-function)
(defvar etaf-portal--host-loader-function)

;;;; Tier 2: Cohesive Retained Runtime, Keymap Stack, Panes & Viewport (On Demand)

(defconst etaf--tier2-features
  '(etaf-observer etaf-behavior etaf-measure etaf-txn etaf-host-bridge
    etaf-reconcile etaf-presentation etaf-error-boundary etaf-runtime
    etaf-events etaf-keys-core etaf-keys-workspace etaf-keys etaf-pane
    etaf-viewport)
  "Ordered Tier-2 features loaded as one cohesive layer on demand.")

(defconst etaf--tier2-triggers
  '(etaf-measure etaf-txn etaf-host-bridge etaf-reconcile etaf-presentation
    etaf-error-boundary etaf-runtime etaf-events etaf-keys-core
    etaf-keys-workspace etaf-keys etaf-pane etaf-viewport)
  "Tier-2 features whose completion triggers loading the rest of Tier-2.")

(defvar etaf--tier2-loaded nil
  "Non-nil once Tier-2 Runtime and Keymap modules have been loaded.")

(defvar etaf--tier2-loading nil
  "Non-nil while `etaf--ensure-tier2' is loading Tier-2 modules.")

(defun etaf--tier2-in-progress-p ()
  "Return non-nil when any Tier-2 feature file is currently mid-load."
  (and load-in-progress
       (stringp load-file-name)
       (memq (intern-soft (file-name-base load-file-name))
             etaf--tier2-features)
       t))

(defun etaf--ensure-tier2 ()
  "Load Tier-2 Runtime, Reconciler, Keymap, Pane and Viewport modules once."
  (unless (or etaf--tier2-loaded etaf--tier2-loading (etaf--tier2-in-progress-p))
    (let ((etaf--tier2-loading t)
          (etaf--loading t))
      (dolist (feat etaf--tier2-features)
        (require feat)))
    (setq etaf--tier2-loaded t)
    (remove-hook 'after-load-functions #'etaf--tier2-after-load)))

(defun etaf--tier2-after-load (file)
  "Complete Tier-2 loading once an outermost Tier-2 module FILE finishes."
  (when (and (not etaf--tier2-loaded)
             (not etaf--tier2-loading)
             (stringp file)
             (memq (intern-soft (file-name-base file)) etaf--tier2-triggers)
             (not (etaf--tier2-in-progress-p)))
    (etaf--ensure-tier2)))

(add-hook 'after-load-functions #'etaf--tier2-after-load)
(with-eval-after-load 'etaf-behavior
  (setq etaf-behavior--ensure-keys-function #'etaf--ensure-tier2))

;;;; Tier 2 & Tier 3: Error Conditions, Public Option Variables & Lazy Subsystems

(define-error 'etaf-observer-error "Invalid ETAF observer operation")
(define-error 'etaf-behavior-error "Invalid ETAF Behavior")
(define-error 'etaf-runtime-error "ETAF runtime error")
(define-error 'etaf-renderer-error "ETAF rendering error")
(define-error 'etaf-event-error "Invalid ETAF Event")
(define-error 'etaf-animation-error "Invalid ETAF animation operation")
(define-error 'etaf-async-error "Invalid ETAF asynchronous operation"
  'etaf-reactive-error)
(define-error 'etaf-async-timeout "ETAF asynchronous operation timed out"
  'etaf-async-error)
(define-error 'etaf-async-cancelled "ETAF asynchronous operation was cancelled"
  'etaf-async-error)
(define-error 'etaf-data-error "Invalid ETAF data operation")
(define-error 'etaf-data-stopped-error "ETAF data controller has been stopped"
  'etaf-data-error)
(define-error 'etaf-store-error "Invalid ETAF Store operation"
  'etaf-reactive-error)
(define-error 'etaf-db-error "Invalid ETAF DB operation")
(define-error 'etaf-db-schema-error "Invalid ETAF DB schema" 'etaf-db-error)
(define-error 'etaf-db-unavailable "SQLite is unavailable" 'etaf-db-error)
(define-error 'etaf-db-commit-unknown "SQLite commit outcome is unknown"
  'etaf-db-error)
(define-error 'etaf-svg-error "Invalid SVG scene input")
(define-error 'etaf-posframe-error "ETAF panel error")

;; Lazy Component stubs (auto-loaded on first compile or instantiation)
(etaf--register-lazy-component 'etaf-error-boundary 'etaf-error-boundary)
(etaf--register-lazy-component 'etaf-viewport-region 'etaf-viewport)
(etaf--register-lazy-component 'etaf-portal 'etaf-portal)
(etaf--register-lazy-component 'etaf-tile-grid 'etaf-tile-grid)
(etaf--register-lazy-component 'etaf-svg-stage 'etaf-svg-stage)
(etaf--register-lazy-component 'etaf-text-grid 'etaf-text-grid)
(etaf--register-lazy-component 'etaf-text-input 'etaf-field)
(etaf--register-lazy-component 'etaf-drop-zone 'etaf-drop)
(etaf--register-lazy-component 'etaf-canvas 'etaf-canvas)
(etaf--register-lazy-component 'etaf-key-help 'etaf-shell-key-help)

;; Lazy function and macro autoloads
(autoload 'etaf-event-kind "etaf-events" nil nil)
(autoload 'etaf-runtime-mount "etaf-runtime" nil nil)
(autoload 'etaf-runtime-unmount "etaf-runtime" nil nil)
(autoload 'etaf-runtime-set-observer "etaf-runtime" nil nil)
(autoload 'etaf-runtime-compare-and-set-observer "etaf-runtime" nil nil)
(autoload 'etaf-runtime-call-operation "etaf-runtime" nil nil)
(autoload 'etaf-runtime-event-begin "etaf-runtime" nil nil)
(autoload 'etaf-runtime-event-end "etaf-runtime" nil nil)
(autoload 'etaf-runtime-p "etaf-txn" nil nil)
(autoload 'etaf-data-selected-p "etaf-data-controller" nil nil)
(autoload 'etaf-data-source-p "etaf-data-source" nil nil)
(autoload 'etaf-performance-report-string "etaf-performance" nil nil)
(autoload 'etaf-posframe-app-record "etaf-posframe-app" nil nil)
(autoload 'etaf-activate "etaf-events" nil t)
(autoload 'etaf-behavior-context-info "etaf-behavior" nil nil)
(autoload 'etaf-behavior-create "etaf-behavior" nil nil)
(autoload 'etaf-current-behavior-context "etaf-behavior" nil nil)
(autoload 'etaf-define-behavior "etaf-behavior" nil nil 'macro)
(autoload 'etaf-call-with-input "etaf-events" nil nil)
(autoload 'etaf-dispatch-event "etaf-events" nil nil)
(autoload 'etaf-drag-step "etaf-keys-workspace" nil nil)
(autoload 'etaf-event-target-within-p "etaf-events" nil nil)
(autoload 'etaf-event-pointer-p "etaf-events" nil nil)
(autoload 'etaf-error-boundary-run "etaf-error-boundary" nil nil)
(autoload 'etaf-define-keymap "etaf-keys-core" nil nil 'macro)
(autoload 'etaf-focus "etaf-events" nil t)
(autoload 'etaf-keymap-reserved-events "etaf-keys-core" nil nil)
(autoload 'etaf-direction "etaf-keys-workspace" nil t)
(autoload 'etaf-transient-begin "etaf-keys-workspace" nil nil)
(autoload 'etaf-focus-next "etaf-events" nil t)
(autoload 'etaf-focus-previous "etaf-events" nil t)
(autoload 'etaf-focus-within "etaf-events" nil nil)
(autoload 'etaf-focusable "etaf-behavior" nil nil)
(autoload 'etaf-focused-host-ref "etaf-events" nil nil)
(autoload 'etaf-input-begin "etaf-events" nil nil)
(autoload 'etaf-input-text "etaf-events" nil nil)
(autoload 'etaf-input-end "etaf-events" nil nil)
(autoload 'etaf-input-active-p "etaf-events" nil nil)
(autoload 'etaf-input-move-direction "etaf-events" nil nil)
(autoload 'etaf-passthrough-begin "etaf-events" nil nil)
(autoload 'etaf-passthrough-end "etaf-events" nil nil)
(autoload 'etaf-passthrough-active-p "etaf-events" nil nil)
(autoload 'etaf-input-edit-command-add "etaf-events" nil nil)
(autoload 'etaf-input-edit-command-remove "etaf-events" nil nil)
(autoload 'etaf-host-ref-bounds "etaf-events" nil nil)
(autoload 'etaf-host-ref-at "etaf-events" nil nil)
(autoload 'etaf-host-ref-size "etaf-events" nil nil)
(autoload 'etaf-host-ref-position "etaf-events" nil nil)
(autoload 'etaf-host-ref-live-p "etaf-host-bridge" nil nil)
(autoload 'etaf-scroll-offset "etaf-events" nil nil)
(autoload 'etaf-scroll-to "etaf-events" nil nil)
(autoload 'etaf-scroll-by "etaf-events" nil nil)
(autoload 'etaf-scroll-viewport "etaf-events" nil nil)
(autoload 'etaf-scroll-into-view "etaf-events" nil nil)
(autoload 'etaf-mount "etaf-runtime" nil nil)
(autoload 'etaf-on-mounted "etaf-txn" nil nil)
(autoload 'etaf-on-unmounted "etaf-txn" nil nil)
(autoload 'etaf-on-updated "etaf-txn" nil nil)
(autoload 'etaf-performance-call-operation "etaf-performance" nil nil)
(autoload 'etaf-performance-clear "etaf-performance" nil t)
(autoload 'etaf-performance-copy-report "etaf-performance" nil t)
(autoload 'etaf-performance-environment-data "etaf-performance" nil nil)
(autoload 'etaf-performance-export "etaf-performance" nil t)
(autoload 'etaf-performance-mode "etaf-performance" nil t)
(autoload 'etaf-performance-operation-buffer-name "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-elapsed "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-gc-count "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-gc-elapsed "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-id "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-kind "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-label "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-p "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-runtime-id "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-stage-summary "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-stages "etaf-performance" nil nil)
(autoload 'etaf-performance-operation-status "etaf-performance" nil nil)
(autoload 'etaf-performance-records "etaf-performance" nil nil)
(autoload 'etaf-performance-report-data "etaf-performance" nil nil)
(autoload 'etaf-performance-show "etaf-performance" nil t)
(autoload 'etaf-performance-stage-category "etaf-performance" nil nil)
(autoload 'etaf-performance-stage-duration "etaf-performance" nil nil)
(autoload 'etaf-performance-stage-metadata "etaf-performance" nil nil)
(autoload 'etaf-performance-stage-name "etaf-performance" nil nil)
(autoload 'etaf-performance-stage-provider "etaf-performance" nil nil)
(autoload 'etaf-performance-stage-status "etaf-performance" nil nil)
(autoload 'etaf-performance-start "etaf-performance" nil nil)
(autoload 'etaf-performance-stop "etaf-performance" nil nil)
(autoload 'etaf-performance-summary "etaf-performance" nil nil)
(autoload 'etaf-performance-with-operation "etaf-performance" nil nil 'macro)
(autoload 'etaf-local-ref "etaf-txn" nil nil)
(autoload 'etaf-prop "etaf-txn" nil nil)
(autoload 'etaf-refit "etaf-runtime" nil nil)
(autoload 'etaf-render "etaf-runtime" nil nil)
(autoload 'etaf-runtime-buffer "etaf-txn" nil nil)
(autoload 'etaf-current-runtime "etaf-txn" nil nil)
(autoload 'etaf-runtime-flush "etaf-runtime" nil nil)
(autoload 'etaf-runtime-revision "etaf-txn" nil nil)
(autoload 'etaf-runtime-update-report "etaf-runtime" nil nil)
(autoload 'etaf-runtime-set-input-finisher "etaf-runtime" nil nil)
(autoload 'etaf-runtime-input-finisher "etaf-txn" nil nil)
(autoload 'etaf-runtime-for-buffer "etaf-txn" nil nil)
(autoload 'etaf-runtime-handler-entries "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-host-ancestries "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-host-props-entries "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-host-props-for "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-update-host-content "etaf-events" nil nil)
(autoload 'etaf-runtime-update-host-contents "etaf-events" nil nil)
(autoload 'etaf-runtime-update-host-geometry "etaf-events" nil nil)
(autoload 'etaf-runtime-update-host-geometries "etaf-events" nil nil)
(autoload 'etaf-runtime-meta "etaf-presentation" nil nil)
(autoload 'etaf-runtime-set-meta "etaf-presentation" nil nil)
(autoload 'etaf-runtime-host-tree "etaf-presentation" nil nil)
(autoload 'etaf-runtime-host-geometries "etaf-presentation" nil nil)
(autoload 'etaf-runtime-trigger-host-press "etaf-presentation" nil nil)
(autoload 'etaf-runtime-focus-host "etaf-presentation" nil nil)
(autoload 'etaf-runtime-scroll-host-into-view "etaf-presentation" nil nil)
(autoload 'etaf-runtime-host-text-offset-at "etaf-presentation" nil nil)
(autoload 'etaf-runtime-set-overlay "etaf-presentation" nil nil)
(autoload 'etaf-runtime-clear-overlay "etaf-presentation" nil nil)
(autoload 'etaf-runtime-set-key-layer "etaf-keys" nil nil)
(autoload 'etaf-runtime-clear-key-layer "etaf-keys" nil nil)
(autoload 'etaf-runtime-set-dismiss-handler "etaf-keys" nil nil)
(autoload 'etaf-runtime-set-host-presentation "etaf-presentation" nil nil)
(autoload 'etaf-runtime-set-host-presentations "etaf-presentation" nil nil)
(autoload 'etaf-runtime-clear-presentations "etaf-presentation" nil nil)
(autoload 'etaf-runtime-list "etaf-inspect" nil nil)
(autoload 'etaf-runtime-inspect-tree "etaf-inspect" nil nil)
(autoload 'etaf-runtime-host-id-at "etaf-inspect" nil nil)
(autoload 'etaf-runtime-inspect-host "etaf-inspect" nil nil)
(autoload 'etaf-runtime-inspect-component "etaf-inspect" nil nil)
(autoload 'etaf-runtime-set-component-binding "etaf-inspect" nil nil)
(autoload 'etaf-runtime-inspect-focus "etaf-inspect" nil nil)
(autoload 'etaf-runtime-commit-summary "etaf-inspect" nil nil)
(autoload 'etaf-runtime-instances "etaf-txn" nil nil)
(autoload 'etaf-runtime-mounted-p "etaf-txn" nil nil)
(autoload 'etaf-runtime-refit "etaf-runtime" nil nil)
(autoload 'etaf-runtime-viewport "etaf-runtime" nil nil)
(autoload 'etaf-image-kitty-available-p "etaf-runtime" nil nil)
(autoload 'etaf-image-kitty-stream-create "etaf-runtime" nil nil)
(autoload 'etaf-image-kitty-stream-grid "etaf-runtime" nil nil)
(autoload 'etaf-image-kitty-stream-present "etaf-runtime" nil nil)
(autoload 'etaf-image-kitty-stream-destroy "etaf-runtime" nil nil)
(autoload 'etaf-display-capabilities "etaf-runtime" nil nil)
(autoload 'etaf-display-metrics "etaf-runtime" nil nil)
(autoload 'etaf-runtime-window-viewport "etaf-runtime" nil nil)
(autoload 'etaf-string-pixel-width "etaf-measure" nil nil)
(autoload 'etaf-toggleable "etaf-behavior" nil nil)
(autoload 'etaf-draggable-controlled "etaf-controlled-behavior" nil nil)
(autoload 'etaf-resizable-controlled "etaf-controlled-behavior" nil nil)
(autoload 'etaf-draggable "etaf-behavior" nil nil)
(autoload 'etaf-resizable "etaf-behavior" nil nil)
(autoload 'etaf-transient-space-borrowed-p "etaf-runtime" nil nil)
(autoload 'etaf-unmount "etaf-runtime" nil nil)
(autoload 'etaf-host-ref-row-spans "etaf-host-bridge" nil nil)
(autoload 'etaf-host-ref-geometry "etaf-host-bridge" nil nil)
(autoload 'etaf-host-surface-rect "etaf-viewport" nil nil)
(autoload 'etaf-runtime-overlay-active-p "etaf-host-bridge" nil nil)
(autoload 'etaf-canvas-cell "etaf-viewport" nil nil)
(autoload 'etaf-canvas-columns "etaf-viewport" nil nil)
(autoload 'etaf-fit-columns "etaf-viewport" nil nil)
(autoload 'etaf-viewport "etaf-viewport" nil nil)
(autoload 'etaf-keymap-define-entries "etaf-keys-core" nil nil)
(autoload 'etaf-portal-register-host "etaf-portal" nil nil)
(autoload 'etaf-portal-host "etaf-portal" nil nil)
(autoload 'etaf-observer-with-stage "etaf-observer" nil nil 'macro)
(autoload 'etaf-runtime-ext-get "etaf-txn" nil nil)
(autoload 'etaf-runtime-ext-put "etaf-txn" nil nil)
(autoload 'etaf-runtime-ext-rem "etaf-txn" nil nil)
(autoload 'etaf-register-renderer "etaf-runtime" nil nil)
(autoload 'etaf-renderer "etaf-runtime" nil nil)
(autoload 'etaf-runtime-set-header-line "etaf-runtime" nil nil)
(autoload 'etaf-runtime-clear-header-line "etaf-runtime" nil nil)
(autoload 'etaf-runtime-require-mounted "etaf-txn" nil nil)
(autoload 'etaf-runtime-host-node "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-node-host-ref "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-handler-for "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-host-ancestor-refs "etaf-host-bridge" nil nil)
(autoload 'etaf-runtime-sorted-host-refs "etaf-host-bridge" nil nil)
(autoload 'etaf-keys-rebuild-base-maps "etaf-keys" nil nil)
(autoload 'etaf-keys-sync "etaf-keys" nil nil)
(autoload 'etaf-keys-bind-fallback "etaf-keys-workspace" nil nil)
(autoload 'etaf-keys-chain "etaf-events" nil nil)
(autoload 'etaf-keys-boundary-p "etaf-events" nil nil)
(autoload 'etaf-keys-scope-root "etaf-events" nil nil)
(autoload 'etaf-keys-scope-stops "etaf-events" nil nil)
(autoload 'etaf-keys-dismiss-ref "etaf-keys-core" nil nil)
(autoload 'etaf-keys-run "etaf-keys-core" nil nil)
(autoload 'etaf-keys-scope-info "etaf-keys" nil nil)
(autoload 'etaf-keys-keymap-metadata "etaf-keys-core" nil nil)
(autoload 'etaf-keys-resolve-binding-key "etaf-keys-core" nil nil)
(autoload 'etaf-keys-reserved-events "etaf-keys-core" nil nil)
(autoload 'etaf-runtime-key-layers "etaf-keys" nil nil)
(autoload 'etaf-runtime-active-keymap "etaf-keys" nil nil)
(autoload 'etaf-transition "etaf-animation" nil nil)
(autoload 'etaf-spring "etaf-animation" nil nil)
(autoload 'etaf-animation-frames "etaf-animation" nil nil)
(autoload 'etaf-animation-tick "etaf-animation" nil nil)
(autoload 'etaf-animation-timeline "etaf-animation" nil nil)
(autoload 'etaf-animation-stop "etaf-animation" nil nil)
(autoload 'etaf-animation-finish "etaf-animation" nil nil)
(autoload 'etaf-animation-active-p "etaf-animation" nil nil)
(autoload 'etaf-animation-interpolate "etaf-animation" nil nil)
(autoload 'etaf-animation-quantize "etaf-animation" nil nil)
(autoload 'etaf-async "etaf-async" nil nil)
(autoload 'etaf-process-run "etaf-process" nil nil)
(autoload 'etaf-process-cancel "etaf-process" nil nil)
(autoload 'etaf-process-live-p "etaf-process" nil nil)
(autoload 'etaf-process-make "etaf-process" nil nil)
(autoload 'etaf-process-call "etaf-process" nil nil)
(autoload 'etaf-cli-service-package-root "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-create "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-p "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-call "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-cancel "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-cancel-all "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-dispose "etaf-cli-service" nil nil)
(autoload 'etaf-cli-service-call-sync "etaf-cli-service" nil nil)
(autoload 'etaf-data-cancel "etaf-data-controller" nil nil)
(autoload 'etaf-data-controller "etaf-data-controller" nil nil)
(autoload 'etaf-data-error "etaf-data-controller" nil nil)
(autoload 'etaf-data-item-identity "etaf-data-controller" nil nil)
(autoload 'etaf-data-items "etaf-data-controller" nil nil)
(autoload 'etaf-data-load "etaf-data-controller" nil nil)
(autoload 'etaf-data-memory-source "etaf-data-source" nil nil)
(autoload 'etaf-data-mutate "etaf-data-controller" nil nil)
(autoload 'etaf-data-mutate-many "etaf-data-controller" nil nil)
(autoload 'etaf-data-mutation-outcome "etaf-data-controller" nil nil)
(autoload 'etaf-data-next-page "etaf-data-controller" nil nil)
(autoload 'etaf-data-page "etaf-data-controller" nil nil)
(autoload 'etaf-data-page-size "etaf-data-controller" nil nil)
(autoload 'etaf-data-previous-page "etaf-data-controller" nil nil)
(autoload 'etaf-data-query "etaf-data-controller" nil nil)
(autoload 'etaf-data-reconciliation-state "etaf-data-controller" nil nil)
(autoload 'etaf-data-retry-reconciliation "etaf-data-controller" nil nil)
(autoload 'etaf-data-reload "etaf-data-controller" nil nil)
(autoload 'etaf-data-select "etaf-data-controller" nil nil)
(autoload 'etaf-data-select-one "etaf-data-controller" nil nil)
(autoload 'etaf-data-selected-item "etaf-data-controller" nil nil)
(autoload 'etaf-data-selected-ref "etaf-data-controller" nil nil)
(autoload 'etaf-data-selection "etaf-data-controller" nil nil)
(autoload 'etaf-data-set-page "etaf-data-controller" nil nil)
(autoload 'etaf-data-set-page-size "etaf-data-controller" nil nil)
(autoload 'etaf-data-set-query "etaf-data-controller" nil nil)
(autoload 'etaf-data-source "etaf-data-source" nil nil)
(autoload 'etaf-data-source-capabilities "etaf-data-source" nil nil)
(autoload 'etaf-data-source-load-page "etaf-data-source" nil nil)
(autoload 'etaf-data-status "etaf-data-controller" nil nil)
(autoload 'etaf-data-stop "etaf-data-controller" nil nil)
(autoload 'etaf-data-total "etaf-data-controller" nil nil)
(autoload 'etaf-list-cache-create "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-put "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-version "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-touch "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-note-success "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-note-failure "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-blocked-p "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-retry-at "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-entry "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-rows "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-total "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-stale-p "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-unchanged-p "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-next "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-start "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-arm "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-armed-p "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-busy-p "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-set-busy "etaf-list-cache" nil nil)
(autoload 'etaf-list-cache-disarm "etaf-list-cache" nil nil)
(autoload 'etaf-store-create "etaf-store" nil nil)
(autoload 'etaf-store-p "etaf-store" nil nil)
(autoload 'etaf-store-get "etaf-store" nil nil)
(autoload 'etaf-store-set "etaf-store" nil nil)
(autoload 'etaf-store-update "etaf-store" nil nil)
(autoload 'etaf-store-patch "etaf-store" nil nil)
(autoload 'etaf-store-select "etaf-store" nil nil)
(autoload 'etaf-store-snapshot "etaf-store" nil nil)
(autoload 'etaf-store-reset "etaf-store" nil nil)
(autoload 'etaf-db-available-p "etaf-db-conn" nil nil)
(autoload 'etaf-db-close "etaf-db-conn" nil nil)
(autoload 'etaf-db-close-all "etaf-db-conn" nil nil)
(autoload 'etaf-db-column "etaf-db-store" nil nil)
(autoload 'etaf-db-count "etaf-db-query" nil nil)
(autoload 'etaf-db-database "etaf-db-store" nil nil)
(autoload 'etaf-db-define-schema "etaf-db-schema" nil nil)
(autoload 'etaf-db-delete "etaf-db-query" nil nil)
(autoload 'etaf-db-exec "etaf-db-query" nil nil)
(autoload 'etaf-db-fts-rebuild "etaf-db-query" nil nil)
(autoload 'etaf-db-fts-search "etaf-db-query" nil nil)
(autoload 'etaf-db-handle-file "etaf-db-conn" nil nil)
(autoload 'etaf-db-handle-p "etaf-db-conn" nil nil)
(autoload 'etaf-db-initialize "etaf-db-store" nil nil)
(autoload 'etaf-db-insert "etaf-db-query" nil nil)
(autoload 'etaf-db-open "etaf-db-schema" nil nil)
(autoload 'etaf-db-open-p "etaf-db-conn" nil nil)
(autoload 'etaf-db-pool-size "etaf-db-conn" nil nil)
(autoload 'etaf-db-query-raw "etaf-db-query" nil nil)
(autoload 'etaf-db-schema-version "etaf-db-schema" nil nil)
(autoload 'etaf-db-select "etaf-db-query" nil nil)
(autoload 'etaf-db-select-one "etaf-db-query" nil nil)
(autoload 'etaf-db-source "etaf-db-store" nil nil)
(autoload 'etaf-db-table "etaf-db-store" nil nil)
(autoload 'etaf-db-table-columns "etaf-db-schema" nil nil)
(autoload 'etaf-db-table-source "etaf-db-store" nil nil)
(autoload 'etaf-db-update "etaf-db-query" nil nil)
(autoload 'etaf-db-upsert "etaf-db-query" nil nil)
(autoload 'etaf-db-with-transaction "etaf-db-query" nil nil 'macro)
(autoload 'etaf-gpu-available-p "etaf-gpu-backend" nil nil)
(autoload 'etaf-gpu-info "etaf-gpu-backend" nil nil)
(autoload 'etaf-gpu-host-pixel-bounds "etaf-gpu-backend" nil nil)
(autoload 'etaf-color-hex "etaf-color" nil nil)
(autoload 'etaf-color-luminance "etaf-color" nil nil)
(autoload 'etaf-state-hover-shift "etaf-color" nil nil)
(autoload 'etaf-state-hover-deepen "etaf-color" nil nil)
(autoload 'etaf-style-border "etaf-color" nil nil)
(autoload 'etaf-color-mix "etaf-color" nil nil)
(autoload 'etaf-color-contrast "etaf-color" nil nil)
(autoload 'etaf-color-legible "etaf-color" nil nil)
(autoload 'etaf-theme-tokens "etaf-color" nil nil)
(autoload 'etaf-host-theme-palette "etaf-host-theme" nil nil)
(autoload 'etaf-host-theme-tokens "etaf-host-theme" nil nil)
(autoload 'etaf-host-theme-css-vars "etaf-host-theme" nil nil)
(autoload 'etaf-host-theme-ref "etaf-host-theme" nil nil)
(autoload 'etaf-theme-families "etaf-dual-theme" nil nil)
(autoload 'etaf-register-theme "etaf-dual-theme" nil nil)
(autoload 'etaf-dual-theme-set "etaf-dual-theme" nil nil)
(autoload 'etaf-register-app-theme "etaf-dual-theme" nil nil)
(autoload 'etaf-define-app-theme "etaf-dual-theme" nil nil 'macro)
(autoload 'etaf-app-theme-variable "etaf-dual-theme" nil nil)
(autoload 'etaf-app-theme-spec "etaf-dual-theme" nil nil)
(autoload 'etaf-set-app-theme "etaf-dual-theme" nil nil)
(autoload 'etaf-select-theme "etaf-dual-theme" nil t)
(autoload 'etaf-dual-theme-palette "etaf-dual-theme" nil nil)
(autoload 'etaf-dual-theme-ref "etaf-dual-theme" nil nil)
(autoload 'etaf-editor-mode "etaf-editor" nil t)
(autoload 'etaf-editor-configure "etaf-editor" nil nil)
(autoload 'etaf-editor-value "etaf-editor" nil nil)
(autoload 'etaf-editor-replace "etaf-editor" nil nil)
(autoload 'etaf-text-input-begin "etaf-field" nil nil)
(autoload 'etaf-text-input-end "etaf-field" nil nil)
(autoload 'etaf-text-input-active-p "etaf-field" nil nil)
(autoload 'etaf-svg-rect "etaf-svg" nil nil)
(autoload 'etaf-svg-circle "etaf-svg" nil nil)
(autoload 'etaf-svg-line "etaf-svg" nil nil)
(autoload 'etaf-svg-path "etaf-svg" nil nil)
(autoload 'etaf-svg-text "etaf-svg" nil nil)
(autoload 'etaf-svg-group "etaf-svg" nil nil)
(autoload 'etaf-svg-image "etaf-svg" nil nil)
(autoload 'etaf-app-open "etaf-app" nil nil)
(autoload 'etaf-app-close "etaf-app" nil t)
(autoload 'etaf-app-state "etaf-app" nil nil)
(autoload 'etaf-app-buffer "etaf-app" nil nil)
(autoload 'etaf-app-id "etaf-app" nil nil)
(autoload 'etaf-app-register "etaf-app" nil nil)
(autoload 'etaf-app-unregister "etaf-app" nil nil)
(autoload 'etaf-app-get "etaf-app" nil nil)
(autoload 'etaf-app-list "etaf-app" nil nil)
(autoload 'etaf-help "etaf-help" nil t)
(autoload 'etaf-help-close "etaf-help" nil t)
(autoload 'etaf-help-data "etaf-help" nil nil)
(autoload 'etaf-palette "etaf-keys-palette" nil t)
(autoload 'etaf-action-menu "etaf-keys-palette" nil nil)
(autoload 'etaf-action-menu-close "etaf-keys-palette" nil t)
(autoload 'etaf-active-pane "etaf-pane" nil nil)
(autoload 'etaf-pane-focus "etaf-pane" nil t)
(autoload 'etaf-pane-next "etaf-pane" nil t)
(autoload 'etaf-pane-previous "etaf-pane" nil t)
(autoload 'etaf-item-actions-open "etaf-keys-palette" nil nil)
(autoload 'etaf-item-actions-open-current "etaf-keys-palette" nil t)
(autoload 'etaf-item-actions-close "etaf-keys-palette" nil nil)
(autoload 'etaf-item-actions-active-target "etaf-keys-palette" nil nil)
(autoload 'etaf-item-actions-trigger "etaf-keys-palette" nil nil)
(autoload 'etaf-quick-jump "etaf-jump" nil t)
(autoload 'etaf-quick-jump-input "etaf-jump" nil nil)
(autoload 'etaf-quick-jump-cancel "etaf-jump" nil t)
(autoload 'etaf-caret-enter "etaf-jump" nil nil)
(autoload 'etaf-caret-exit "etaf-jump" nil nil)
(autoload 'etaf-caret-toggle "etaf-jump" nil t)
(autoload 'etaf-caret-active-p "etaf-jump" nil nil)
(autoload 'etaf-keys-effective-bindings "etaf-keys-palette" nil nil)
(autoload 'etaf-keys-check-conflict "etaf-keys-palette" nil nil)
(autoload 'etaf-activity-publish "etaf-activity" nil nil)
(autoload 'etaf-activity-remove "etaf-activity" nil nil)
(autoload 'etaf-activity-get "etaf-activity" nil nil)
(autoload 'etaf-activity-list "etaf-activity" nil nil)
(autoload 'etaf-activity-ref "etaf-activity" nil nil)
(autoload 'etaf-activity-invoke "etaf-activity" nil nil)
(autoload 'etaf-notify "etaf-activity" nil nil)
(autoload 'etaf-notify-dismiss "etaf-activity" nil nil)
(autoload 'etaf-notify-clear "etaf-activity" nil nil)
(autoload 'etaf-notify-list "etaf-activity" nil nil)
(autoload 'etaf-notify-ref "etaf-activity" nil nil)
(autoload 'etaf-posframe-show "etaf-posframe-panel" nil nil)
(autoload 'etaf-posframe-reshape "etaf-posframe-panel" nil nil)
(autoload 'etaf-posframe-focus "etaf-posframe-panel" nil nil)
(autoload 'etaf-posframe-unfocus "etaf-posframe-panel" nil nil)
(autoload 'etaf-posframe-drag "etaf-posframe-layout" nil nil)
(autoload 'etaf-posframe-hide "etaf-posframe-panel" nil t)
(autoload 'etaf-posframe-toggle "etaf-posframe-panel" nil nil)
(autoload 'etaf-posframe-refresh "etaf-posframe-layout" nil t)
(autoload 'etaf-posframe-register-app "etaf-posframe-app" nil nil)
(autoload 'etaf-posframe-bind-app "etaf-posframe-app" nil nil)
(autoload 'etaf-posframe-bind-apps "etaf-posframe-app" nil nil)
(autoload 'etaf-posframe-app-quit "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-app "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-cycle "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-app-prefix "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-move "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-resize "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-send-key "etaf-posframe-app" nil t)
(autoload 'etaf-posframe-panel-frame "etaf-posframe-layout" nil nil)
(autoload 'etaf-posframe-live-p "etaf-posframe-options" nil nil)
(autoload 'etaf-posframe-panels "etaf-posframe-options" nil nil)
(autoload 'etaf-posframe-theme "etaf-posframe-options" nil nil)

;; Pre-declared public hooks and variables for Tier-2 and Tier-3 subsystems
(defvar etaf-cursor-follows-input-modality nil)
(defvar etaf-runtime-mount-functions nil)
(defvar etaf-runtime-after-commit-functions nil)
(defvar etaf-runtime-unmount-functions nil)
(defvar etaf-runtime-after-flush-functions nil)
(defvar etaf-runtime-meta-change-functions nil)
(defvar etaf-runtime-focus-change-functions nil)
(defvar etaf-overlay-sync-functions nil)

(defvar etaf-base-map (make-sparse-keymap))
(defvar etaf-key-standard-actions
  '((:refresh . "g")
    (:theme   . "T")
    (:search  . "/")
    (:close   . "q")
    (:palette . ":")
    (:actions . ".")))
(defvar etaf-key-app-overrides nil)
(defvar etaf-direction-scheme 'arrows)
(defvar etaf-key-control-directions t)
(defvar etaf-key-edit-submit "C-c C-c")
(defvar etaf-key-edit-cancel "C-c C-k")
(defvar etaf-key-focus-echo t)
(defvar etaf-key-auto-ascii-on-navigation t)
(defvar etaf-key-help-open "?")
(defvar etaf-key-quick-jump "M-f")
(defvar etaf-key-quick-jump-alphabet "asdfghjklqwertyuiop")
(defvar etaf-key-caret-toggle "C-c v")
(defvar etaf-key-palette-open ":")
(defvar etaf-palette-providers nil)
(defvar etaf-help-view-function
  (lambda (data close)
    (etaf-node 'etaf-key-help (list :data data :on-close close) nil)))
(defvar etaf-key-navigation-enter-hook nil)
(defvar etaf-keys-base-binding-functions nil)
(defvar etaf-keys-pane-provider-function nil)
(defvar etaf-keys-pane-focus-hook nil)
(defvar etaf-keys-pane-cycle-function nil)
(defvar etaf-keys-modal-guard-functions nil)
(defvar etaf-keys-dismiss-functions nil)
(defvar etaf-keys-help-active-function nil)
(defvar etaf-keys-close-function nil)
(defvar etaf-keys-reserved-event-functions nil)

(defvar etaf-inspect-value-preview-functions nil)
(defvar etaf-inspect-binding-format-functions nil)
(defvar etaf-inspect-help-data-function #'etaf-help-data)
(defvar etaf-app-register-functions nil)
(defvar etaf-activity-change-functions nil)
(defvar etaf-notify-functions nil)

(defvar etaf-performance-max-records 200)

(defvar etaf-animation-frame-rate 30)
(defvar etaf-animation-enabled t)
(defvar etaf-animation-paused nil)
(defvar etaf-animation-speed 1.0)
(defvar etaf-animation-color-space 'rgb)
(defvar etaf-animation-pause-hidden nil)
(defvar etaf-animation-spring-presets
  '((snappy . (:stiffness 320 :damping 28 :mass 1.0))
    (gentle . (:stiffness 120 :damping 18 :mass 1.0))
    (bouncy . (:stiffness 260 :damping 12 :mass 1.0))
    (stiff  . (:stiffness 420 :damping 34 :mass 1.0))))
(defvar etaf-animation-interpolators nil)

(defun etaf--cubic-bezier-seed (x1 y1 x2 y2)
  "Return CSS cubic-bezier(X1, Y1, X2, Y2) curve for `etaf-animation-easings'."
  (lambda (progress)
    (if (or (<= progress 0) (>= progress 1))
        progress
      (let ((low 0.0) (high 1.0) (mid 0.5))
        (dotimes (_ 24)
          (setq mid (* 0.5 (+ low high)))
          (let* ((r (- 1.0 mid))
                 (x (+ (* 3.0 r r mid x1)
                       (* 3.0 r mid mid x2)
                       (* mid mid mid))))
            (if (< x progress) (setq low mid) (setq high mid))))
        (let ((r (- 1.0 mid)))
          (+ (* 3.0 r r mid y1)
             (* 3.0 r mid mid y2)
             (* mid mid mid)))))))

(defvar etaf-animation-easings
  (list (cons 'linear #'identity)
        (cons 'ease (etaf--cubic-bezier-seed 0.25 0.1 0.25 1.0))
        (cons 'ease-in (etaf--cubic-bezier-seed 0.42 0.0 1.0 1.0))
        (cons 'ease-out (etaf--cubic-bezier-seed 0.0 0.0 0.58 1.0))
        (cons 'ease-in-out (etaf--cubic-bezier-seed 0.42 0.0 0.58 1.0))))

(defvar etaf-theme-family 'paper)
(defvar etaf-theme-appearance 'auto)
(defvar etaf-custom-themes nil)

(defvar etaf-posframe-default-width 56)
(defvar etaf-posframe-default-max-height 30)
(defvar etaf-posframe-move-step 3)
(defvar etaf-posframe-resize-step 1)
(defvar etaf-posframe-dark-shade 0.5)
(defvar etaf-posframe-dark-surface "#101214")
(defvar etaf-posframe-surface-lift 0.03)
(defvar etaf-posframe-focus-follows-mouse nil)
(defvar etaf-posframe-hide-inactive (not (eq system-type 'windows-nt)))
(defvar etaf-posframe-border-width 1)
(defvar etaf-posframe-border-focus-strength 0.60)
(defvar etaf-posframe-border-hover-strength 0.30)
(defvar etaf-posframe-app-repeat-delay 0.3)
(defvar etaf-posframe-apps nil)
(defvar etaf-posframe-app-map (make-sparse-keymap))
(defvar etaf-posframe-panel-keys
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "q") #'etaf-posframe-hide)
    map))

;; Late-bound subsystem loaders
(with-eval-after-load 'etaf-runtime
  (setq etaf--renderer-loader-function
        (lambda (name)
          (when (memq name '(gpu gpu-mock))
            (require 'etaf-gpu-backend)))))

(with-eval-after-load 'etaf-portal
  (setq etaf-portal--host-loader-function
        (lambda (target)
          (pcase target
            ('child-frame (require 'etaf-posframe-modal))
            ('pip-frame (require 'etaf-posframe-pool))))))

(add-hook 'etaf-app-register-functions
          (lambda (_id manifest)
            (when (plist-get manifest :theme)
              (require 'etaf-dual-theme))))

(defconst etaf--root
  (or (catch 'found
        (dolist (file (list (and load-file-name
                                 (not (string-suffix-p ".eln" load-file-name))
                                 load-file-name)
                            (locate-library "etaf")
                            buffer-file-name))
          (when (stringp file)
            (let ((dir (file-name-directory file)))
              (when (and dir
                         (or (file-exists-p (expand-file-name "etaf.el" dir))
                             (file-exists-p (expand-file-name "etaf.elc" dir))))
                (throw 'found dir))))))
      default-directory)
  "Directory of the `etaf' package entry.")

(defun etaf--load-example (rel-path sym)
  "Load example REL-PATH under `etaf--root' and verify SYM is redefined."
  (let ((before (symbol-function sym)))
    (load (expand-file-name rel-path etaf--root) nil t)
    (when (eq (symbol-function sym) before)
      (error "%s did not redefine %s" rel-path sym))))

(defun etaf-animation-example-open ()
  "Mount the animation theatre and return its buffer."
  (interactive)
  (etaf--load-example "examples/etaf-animation-example"
                      #'etaf-animation-example-open)
  (if (called-interactively-p 'interactive)
      (call-interactively #'etaf-animation-example-open)
    (etaf-animation-example-open)))

(provide 'etaf)
;;; etaf.el ends here
