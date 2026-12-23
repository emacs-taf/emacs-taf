;;; etaf.el --- Text application framework facade -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.3.27
;; Package-Requires: ((emacs "29.1") (ebox "3.1.20") (ecss "0.1.5"))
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
;;;###autoload (autoload 'etaf-activate "etaf" nil t)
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
;;;###autoload (autoload 'etaf-behavior-context-info "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-behavior-create "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-current-behavior-context "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-define-behavior "etaf" nil nil 'macro)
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
;;;###autoload (autoload 'etaf-call-with-input "etaf" nil nil)
;; Run zero-argument native input READER from the current Host event callback.
;; Ebox restores logical focus and checks that the same mounted Host remains
;; visible and enabled; invalidation signals a subtype of quit. Return the
;; reader result without applying application state. Reader errors and user
;; quit propagate. Calls outside events signal etaf-event-error. Native editing
;; owns its minibuffer or separate buffer; it must not edit the rendered surface.
;;
;; Function: etaf-dispatch-event (runtime host-ref kind &optional payload (payload-p nil))
;;;###autoload (autoload 'etaf-dispatch-event "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-drag-step "etaf" nil nil)
;; Drag HOST-REF in mounted RUNTIME (nil: current) by COLUMNS and ROWS from the
;; keyboard and return HOST-REF.  Dispatch one `start' and one `end' gesture to
;; its :on-drag with a pixel delta of COLUMNS character widths and ROWS line
;; heights, so every pointer drag handler, including the draggable and
;; resizable Behaviors, also works from keys.  The gestures carry `:keyboard'
;; t.  Non-numeric steps or a missing Host signal etaf-event-error.
;;
;; Function: etaf-event-target-within-p (host-ref)
;;;###autoload (autoload 'etaf-event-target-within-p "etaf" nil nil)
;; Return non-nil when the current event's target is HOST-REF or inside it.
;; Call from an event callback.  In an ancestor `:on-press-capture' callback the
;; target is the Host whose press callback ran; in any other callback it is the
;; callback's own Host.  HOST-REF is compared with `equal' against the target and
;; its committed Host ancestors, so a root shell can tell a press inside an open
;; panel from one on the surface around it.  Outside an event callback signal
;; `etaf-event-error'.
;;
;; Function: etaf-event-pointer-p ()
;;;###autoload (autoload 'etaf-event-pointer-p "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-error-boundary-run "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-define-keymap "etaf" nil nil 'macro)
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
;;;###autoload (autoload 'etaf-focus "etaf" nil t)
;; Move focus to HOST-REF in mounted RUNTIME and move point to its position.
;;
;; Function: etaf-keymap-reserved-events (keymap)
;;;###autoload (autoload 'etaf-keymap-reserved-events "etaf" nil nil)
;; Return reserved interrupt events (`[escape]', `[?\C-g]') bound in KEYMAP.
;;
;; Function: etaf-direction (direction &optional runtime)
;;;###autoload (autoload 'etaf-direction "etaf" nil t)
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
;;;###autoload (autoload 'etaf-transient-begin "etaf" nil nil)
;; Install a transient keymap with unified `Escape' and `C-g' cancellation.
;;
;; Function: etaf-focus-next (&optional runtime)
;;;###autoload (autoload 'etaf-focus-next "etaf" nil t)
;; Focus the next visible Host in mounted RUNTIME.
;;
;; Function: etaf-focus-previous (&optional runtime)
;;;###autoload (autoload 'etaf-focus-previous "etaf" nil t)
;; Focus the previous visible Host in mounted RUNTIME.
;;
;; Function: etaf-focus-within (runtime host-ref &optional count)
;;;###autoload (autoload 'etaf-focus-within "etaf" nil nil)
;; Navigate inside HOST-REF's committed subtree in RUNTIME.
;;
;; Function: etaf-focusable (&rest attributes)
;;;###autoload (autoload 'etaf-focusable "etaf" nil nil)
;; Return a focusable Behavior from ATTRIBUTES.
;;
;; Function: etaf-focused-host-ref (&optional runtime)
;;;###autoload (autoload 'etaf-focused-host-ref "etaf" nil nil)
;; Return Ebox's current focus Host reference in mounted RUNTIME.
;;
;;
;;
;; Function: etaf-input-begin (runtime host-ref &rest options)
;;;###autoload (autoload 'etaf-input-begin "etaf" nil nil)
;; Start native editing of a mounted text Host's value; return a session.
;; Typed keys edit the value with ordinary Emacs commands, undo and input
;; methods while the Host keeps its layout, padding and borders and shows
;; each edit at once. OPTIONS are `ebox-input-begin''s :on-change, :on-leave,
;; :keymap and :local-variables. Publications continue; publishing the
;; session value into the Host is a no-op and another value replaces it.
;; Host, Runtime and single-session rules are errors.
;;
;; Function: etaf-input-text (session)
;;;###autoload (autoload 'etaf-input-text "etaf" nil nil)
;; Return a session's current property-free value, or nil once it ended.
;;
;; Function: etaf-input-end (session)
;;;###autoload (autoload 'etaf-input-end "etaf" nil nil)
;; End a session and return its value; the Host keeps displaying it.
;;
;; Function: etaf-input-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-input-active-p "etaf" nil nil)
;; Return a mounted Runtime's active input session, or nil.
;;
;; Function: etaf-input-move-direction (direction &optional runtime)
;;;###autoload (autoload 'etaf-input-move-direction "etaf" nil nil)
;; Move the active input session caret in DIRECTION (`left', `right', `up' or
;; `down') in mounted RUNTIME.  Return `moved', `boundary', or nil without an
;; active session.
;;
;; Function: etaf-passthrough-begin (runtime host-ref &rest options)
;;;###autoload (autoload 'etaf-passthrough-begin "etaf" nil nil)
;; Start a raw key passthrough session on mounted HOST-REF in RUNTIME.
;; OPTIONS are `ebox-passthrough-begin''s `:keymap' (required), `:on-leave' and
;; `:on-end'.  While active, ETAF scoped and framework-reserved keys yield to
;; `:keymap'.  Signals `etaf-event-error' when HOST-REF is missing, or
;; `ebox-input-error' on invalid options or an existing session.
;;
;; Function: etaf-passthrough-end (session)
;;;###autoload (autoload 'etaf-passthrough-end "etaf" nil nil)
;; End passthrough SESSION and return t, or nil when already ended.
;;
;; Function: etaf-passthrough-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-passthrough-active-p "etaf" nil nil)
;; Return a mounted Runtime's active passthrough session, or nil.
;;
;; Function: etaf-input-edit-command-add (command)
;;;###autoload (autoload 'etaf-input-edit-command-add "etaf" nil nil)
;; Add COMMAND to the commands that edit a native input session's text.
;; A command in this list that is bound in a session keymap edits the session
;; value; other session bindings run in the mounted buffer.  A value that is
;; not a command symbol signals `wrong-type-argument'.  Return the updated
;; list.
;;
;; Function: etaf-input-edit-command-remove (command)
;;;###autoload (autoload 'etaf-input-edit-command-remove "etaf" nil nil)
;; Remove COMMAND from the native input session's text-editing commands.
;; Return the updated list.
;;
;; Function: etaf-host-ref-bounds (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-bounds "etaf" nil nil)
;; Return live Ebox bounds for HOST-REF in mounted RUNTIME.
;; The (START . END) span runs from the Host's first visible painted cell to
;; the end of its last painted row.  A `:visibility hidden' Host in flow
;; reports its blank slot; the result is nil when the Host owns no cells.
;;
;; Function: etaf-host-ref-at (runtime &optional position predicate)
;;;###autoload (autoload 'etaf-host-ref-at "etaf" nil nil)
;; Return the explicit `:ref' of the innermost Host painted at POSITION
;; (default point) in mounted RUNTIME, walking outwards to enclosing Hosts.
;; PREDICATE, when non-nil, selects the first reference it accepts, so a list
;; can map point to its row (`etaf-host-ref-position' is the inverse).
;; Generated references are never returned; nil means no matching Host.
;;
;; Variable: etaf-cursor-follows-input-modality
;;;###autoload (autoload 'etaf-cursor-follows-input-modality "etaf" nil nil)
;; Whether a mounted canvas hides its cursor after a pointer click.
;; Nil by default so a mounted buffer keeps Emacs's native blinking cursor
;; visible wherever point is placed by clicks or keyboard motion.  Set to
;; non-nil (globally or via `setq-local') to opt into hiding the cursor after
;; a pointer click until the next keyboard command; applications that want no
;; cursor at all should pass `:cursor nil' to `etaf-app-open'.
;;
;; Function: etaf-host-ref-size (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-size "etaf" nil nil)
;; Return the committed painted border-box size as (WIDTH-PIXELS . HEIGHT-ROWS).
;; RUNTIME must be mounted. Margins and neighbouring columns are excluded;
;; clipping reduces the result, and absent or wholly hidden Hosts return nil.
;; Read after layout to prepare resources; the query does not publish and is
;; not intended for per-frame polling.
;;
;; Function: etaf-host-ref-position (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-position "etaf" nil nil)
;; Return the first live Ebox position for HOST-REF in RUNTIME.
;;
;; Function: etaf-scroll-offset (runtime host-ref)
;;;###autoload (autoload 'etaf-scroll-offset "etaf" nil nil)
;; Return the scroll offset in lines of a Host with `:overflow scroll'.
;; RUNTIME must be mounted; an unknown HOST-REF signals an error.
;;
;; Function: etaf-scroll-to (runtime host-ref offset)
;;;###autoload (autoload 'etaf-scroll-to "etaf" nil nil)
;; Scroll a Host to OFFSET lines, `start' or `end'; return the clamped offset.
;; Combine `end' with the `:scroll-anchor end' style for chat and log views:
;; the Host then starts at and follows its last line until the user scrolls
;; away, and scrolling back to the end pins it again.
;;
;; Function: etaf-scroll-by (runtime host-ref delta)
;;;###autoload (autoload 'etaf-scroll-by "etaf" nil nil)
;; Scroll a Host by DELTA lines (negative scrolls up); return the new offset.
;;
;; Function: etaf-scroll-viewport (runtime delta)
;;;###autoload (autoload 'etaf-scroll-viewport "etaf" nil nil)
;; Scroll the active reading viewport in mounted RUNTIME by DELTA lines
;; (negative scrolls up): scrolls any enclosing scrollable Host at point first,
;; then falls back to scrolling the window displaying RUNTIME's buffer.
;; Return DELTA.
;;
;; Function: etaf-scroll-into-view (runtime host-ref &optional align)
;;;###autoload (autoload 'etaf-scroll-into-view "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-mount "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-on-mounted "etaf" nil nil)
;; Run CALLBACK after the current Component is first published.
;;
;; Function: etaf-on-unmounted (callback)
;;;###autoload (autoload 'etaf-on-unmounted "etaf" nil nil)
;; Run CALLBACK when the current Component is disposed.
;;
;; Function: etaf-on-updated (callback)
;;;###autoload (autoload 'etaf-on-updated "etaf" nil nil)
;; Run CALLBACK after the current Component participates in an update.
;;
;; Function: etaf-performance-call-operation (runtime kind label function)
;;;###autoload (autoload 'etaf-performance-call-operation "etaf" nil nil)
;; Call FUNCTION as KIND and LABEL through RUNTIME's operation boundary.
;;
;; Function: etaf-performance-clear ()
;;;###autoload (autoload 'etaf-performance-clear "etaf" nil t)
;; Clear completed and unfinished performance records.
;;
;; Function: etaf-performance-copy-report ()
;;;###autoload (autoload 'etaf-performance-copy-report "etaf" nil t)
;; Copy all retained performance records to the kill ring.
;;
;; Function: etaf-performance-environment-data ()
;;;###autoload (autoload 'etaf-performance-environment-data "etaf" nil nil)
;; Return the environment snapshot used to interpret latency records.
;;
;; Function: etaf-performance-export (file)
;;;###autoload (autoload 'etaf-performance-export "etaf" nil t)
;; Export all retained performance records to FILE.
;;
;; When called interactively, suggest a timestamped `.eld' file.  Refuse to
;; overwrite an existing file.
;;
;; Variable: etaf-performance-max-records
;; Maximum completed operations retained by the recorder.
;;
;; Function: etaf-performance-mode (&optional arg)
;;;###autoload (autoload 'etaf-performance-mode "etaf" nil t)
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
;; Function: etaf-performance-operation-elapsed (x)
;;;###autoload (autoload 'etaf-performance-operation-elapsed "etaf" nil nil)
;; Access slot "elapsed" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-gc-count (x)
;;;###autoload (autoload 'etaf-performance-operation-gc-count "etaf" nil nil)
;; Access slot "gc-count" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-gc-elapsed (x)
;;;###autoload (autoload 'etaf-performance-operation-gc-elapsed "etaf" nil nil)
;; Access slot "gc-elapsed" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-id (x)
;;;###autoload (autoload 'etaf-performance-operation-id "etaf" nil nil)
;; Access slot "id" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-kind (x)
;;;###autoload (autoload 'etaf-performance-operation-kind "etaf" nil nil)
;; Access slot "kind" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-label (x)
;;;###autoload (autoload 'etaf-performance-operation-label "etaf" nil nil)
;; Access slot "label" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-p (x)
;;;###autoload (autoload 'etaf-performance-operation-p "etaf" nil nil)
;;
;;
;; Function: etaf-performance-operation-runtime-id (x)
;;;###autoload (autoload 'etaf-performance-operation-runtime-id "etaf" nil nil)
;; Access slot "runtime-id" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-stage-summary (operation)
;;;###autoload (autoload 'etaf-performance-operation-stage-summary "etaf" nil nil)
;; Summarize flat provider stages in OPERATION by category.
;;
;; Each result contains `:category', `:count', and `:duration-ms'.  Provider
;; durations may overlap and are therefore never presented as exclusive time.
;;
;; Function: etaf-performance-operation-stages (x)
;;;###autoload (autoload 'etaf-performance-operation-stages "etaf" nil nil)
;; Access slot "stages" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-operation-status (x)
;;;###autoload (autoload 'etaf-performance-operation-status "etaf" nil nil)
;; Access slot "status" of `etaf-performance-operation' struct X.
;;
;;
;; Function: etaf-performance-records (&optional runtime-id)
;;;###autoload (autoload 'etaf-performance-records "etaf" nil nil)
;; Return newest-first immutable snapshots of completed records.
;; When RUNTIME-ID is non-nil, select only that integer observer report identity,
;; as exposed by `etaf-performance-operation-runtime-id'.  This also selects
;; historical records after unmount or reuse of a buffer name.  Omitted or nil
;; RUNTIME-ID selects all retained records.
;;
;; Function: etaf-performance-report-data (&optional (records (etaf-performance-records)))
;;;###autoload (autoload 'etaf-performance-report-data "etaf" nil nil)
;; Return a detached portable report for completed RECORDS. Omitted RECORDS
;; selects retained records; explicit nil selects none. The versioned plist
;; includes :format-version, :environment, :summary and :operations. Operations
;; identify :id, :runtime-id and :buffer-name and contain flat :stages with
;; :provider, :stage, :duration-ms and provider :metadata. Nested provider
;; durations may overlap. This read-only operation does not clear recordings,
;; install observers, change the Runtime or invoke recorded application code.
;;
;; Function: etaf-performance-show ()
;;;###autoload (autoload 'etaf-performance-show "etaf" nil t)
;; Show retained ETAF operations and stages in a tabulated panel.
;;
;; Function: etaf-performance-stage-category (x)
;;;###autoload (autoload 'etaf-performance-stage-category "etaf" nil nil)
;; Access slot "category" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-duration (x)
;;;###autoload (autoload 'etaf-performance-stage-duration "etaf" nil nil)
;; Access slot "duration" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-metadata (x)
;;;###autoload (autoload 'etaf-performance-stage-metadata "etaf" nil nil)
;; Access slot "metadata" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-name (x)
;;;###autoload (autoload 'etaf-performance-stage-name "etaf" nil nil)
;; Access slot "name" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-provider (x)
;;;###autoload (autoload 'etaf-performance-stage-provider "etaf" nil nil)
;; Access slot "provider" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-stage-status (x)
;;;###autoload (autoload 'etaf-performance-stage-status "etaf" nil nil)
;; Access slot "status" of `etaf-performance-stage' struct X.
;;
;;
;; Function: etaf-performance-start (runtime)
;;;###autoload (autoload 'etaf-performance-start "etaf" nil nil)
;; Attach the recorder to mounted RUNTIME and return RUNTIME.
;;
;; Attachment is idempotent for this recorder.  A Runtime already owned by a
;;   different observer is rejected rather than replaced.
;;
;; Function: etaf-performance-stop (runtime)
;;;###autoload (autoload 'etaf-performance-stop "etaf" nil nil)
;; Detach this recorder from RUNTIME and return RUNTIME.
;;
;; If another observer replaced the recorder sink, leave that observer intact.
;;
;; Function: etaf-performance-summary (&optional (records (etaf-performance-records)))
;;;###autoload (autoload 'etaf-performance-summary "etaf" nil nil)
;; Summarize completed RECORDS by operation kind and label.
;; Omitted RECORDS selects all retained records; explicit nil selects none.
;;
;; Macro: etaf-performance-with-operation ((runtime kind label) &rest body)
;;;###autoload (autoload 'etaf-performance-with-operation "etaf" nil nil 'macro)
;; Evaluate BODY through RUNTIME's canonical operation boundary.
;;
;; Function: etaf-local-ref (name)
;;;###autoload (autoload 'etaf-local-ref "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-prop "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-refit "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-render "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-buffer "etaf" nil nil)
;; Access slot "buffer" of `etaf-runtime' struct X.
;;
;; Function: etaf-current-runtime ()
;;;###autoload (autoload 'etaf-current-runtime "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-flush "etaf" nil nil)
;; Settle mounted RUNTIME's pending reactive work and return its revision.
;; Work that a failed update discarded is retried with it.
;; Inside `etaf-call-with-batch' or a running commit the pending work stays
;; deferred to that boundary and the current revision is returned.
;; RUNTIME defaults to the Runtime of the current buffer.
;;
;; Function: etaf-runtime-revision (runtime)
;;;###autoload (autoload 'etaf-runtime-revision "etaf" nil nil)
;; Return RUNTIME's committed revision, an integer that increases once for
;; every commit that changed its buffer (ordinary reactive work, Host content
;; or geometry updates, and `etaf-runtime-refit' or `etaf-refit' calls that
;; changed the layout).  Tests and benchmarks compare revisions
;; to observe that a change was published.
;;
;; Function: etaf-runtime-update-report (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-update-report "etaf" nil nil)
;; Return the last buffer update report of mounted RUNTIME, or nil.
;; The plist is the engine's flush report for the last commit: its strategy,
;; the edited range count, the line count, the ranges and the flush counter.
;; RUNTIME defaults to the Runtime of the current buffer; a non-mounted
;; Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-input-finisher (runtime finisher)
;;;###autoload (autoload 'etaf-runtime-set-input-finisher "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-input-finisher "etaf" nil nil)
;; Access slot "input-finisher" of `etaf-runtime' struct X.
;;
;; Function: etaf-runtime-for-buffer (buffer-or-name)
;;;###autoload (autoload 'etaf-runtime-for-buffer "etaf" nil nil)
;; Return the live Runtime mounted in BUFFER-OR-NAME, or nil.
;;
;; Function: etaf-runtime-handler-entries (runtime)
;;;###autoload (autoload 'etaf-runtime-handler-entries "etaf" nil nil)
;; Return committed handler contribution entries for RUNTIME.
;;
;; Function: etaf-runtime-host-ancestries (runtime host-refs)
;;;###autoload (autoload 'etaf-runtime-host-ancestries "etaf" nil nil)
;; Return committed semantic ancestries for HOST-REFS in RUNTIME.
;; The result is a hash table mapping each found reference to its lineage list
;; (REF PARENT-REF ... ROOT-REF).  Missing references are absent.  Callers use
;; it for overlapping hit tests; the lookup walks the retained Host parents.
;;
;; Function: etaf-runtime-host-props-entries (runtime)
;;;###autoload (autoload 'etaf-runtime-host-props-entries "etaf" nil nil)
;; Return committed Host contribution entries for RUNTIME.
;;
;; Function: etaf-runtime-host-props-for (runtime host-ref)
;;;###autoload (autoload 'etaf-runtime-host-props-for "etaf" nil nil)
;; Return committed semantic Host props for HOST-REF in RUNTIME.
;; The plist spine is fresh; contained values preserve identity and are
;; read-only. Later geometry publication does not replace fields in this copy.
;;
;; Function: etaf-runtime-update-host-content (runtime host-ref content)
;;;###autoload (autoload 'etaf-runtime-update-host-content "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-update-host-contents "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-update-host-geometry "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-update-host-geometries "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-meta "etaf" nil nil)
;; Return a detached copy of mounted RUNTIME's resolved metadata plist, or nil.
;; RUNTIME defaults to the active or current-buffer Runtime.  An unmounted
;; Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-meta (runtime meta)
;;;###autoload (autoload 'etaf-runtime-set-meta "etaf" nil nil)
;; Set mounted RUNTIME's metadata plist to META and return the resolved plist.
;; META is nil or a proper plist whose values may be static data, `etaf-ref',
;; `etaf-computed' or zero-argument functions.  Reactive updates notify
;; `etaf-runtime-meta-change-functions'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-host-tree (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-host-tree "etaf" nil nil)
;; Return the committed application Host tree of mounted RUNTIME as read-only data.
;; RUNTIME defaults to the active or current-buffer Runtime.  Each node is a
;; plist with `:id', `:ref', `:tag', `:text', `:props', `:geometry' and
;; `:children'.  Transient surfaces, overlays and attached presentation
;; companions are excluded, and `:text' always holds the application's
;; authoritative text even when a presentation overrides or decorates display.
;; An unmounted Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-host-geometries (runtime host-ids)
;;;###autoload (autoload 'etaf-runtime-host-geometries "etaf" nil nil)
;; Return live geometry and visibility for integer HOST-IDS in mounted RUNTIME.
;; Returns an alist of `(HOST-ID . PLIST)' entries holding `:x', `:y', `:width',
;; `:height', `:clip-top', `:clip-bottom' and `:visible-p'.  `:y' reflects all
;; enclosing `:overflow scroll' offsets and `:clip-top'/`:clip-bottom' intersect
;; clipping ancestors with the displaying window.  An unmounted Runtime or
;; non-list HOST-IDS signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-trigger-host-press (runtime host-id)
;;;###autoload (autoload 'etaf-runtime-trigger-host-press "etaf" nil nil)
;; Dispatch an enabled `press' event on committed integer HOST-ID in RUNTIME.
;; Return non-nil when dispatched, or nil when HOST-ID is absent or carries no
;; enabled `:on-press' handler.  An unmounted Runtime or non-integer HOST-ID
;; signals `etaf-runtime-error'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-focus-host (runtime host-id)
;;;###autoload (autoload 'etaf-runtime-focus-host "etaf" nil nil)
;; Move logical focus to committed integer HOST-ID in mounted RUNTIME.
;; Return non-nil when focused, or nil when absent or ineligible.  An unmounted
;; Runtime or non-integer HOST-ID signals `etaf-runtime-error'.  Forbidden
;; during rendering.
;;
;; Function: etaf-runtime-scroll-host-into-view (runtime host-id &optional align)
;;;###autoload (autoload 'etaf-runtime-scroll-host-into-view "etaf" nil nil)
;; Scroll enclosing scrollers (and displaying Emacs window when needed) in
;; mounted RUNTIME so committed integer HOST-ID is visible.  ALIGN is nil,
;; `start' or `end'.  Return non-nil when HOST-ID was live.  Invalid arguments
;; signal `etaf-runtime-error'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-host-text-offset-at (runtime &optional position)
;;;###autoload (autoload 'etaf-runtime-host-text-offset-at "etaf" nil nil)
;; Return text Host offset and active region info at POSITION in RUNTIME, or
;; nil when POSITION (default point) is not on a text Host.  Returns a plist
;; `(:id HOST-ID :offset CHAR-OFFSET :text TEXT :region REGION)'.  An unmounted
;; Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-overlay (runtime key view &optional origin)
;;;###autoload (autoload 'etaf-runtime-set-overlay "etaf" nil nil)
;; Mount, patch in place, or clear named root-layer overlay KEY with VIEW in
;; mounted RUNTIME without remounting application Components or firing
;; `etaf-runtime-after-commit-functions'.  KEY is a non-nil symbol; nil VIEW
;; removes KEY.  VIEW inherits ORIGIN's (or root's) Context and Theme.  Return
;; non-nil when changed.  Forbidden during rendering.
;;
;; Function: etaf-runtime-clear-overlay (runtime &optional key)
;;;###autoload (autoload 'etaf-runtime-clear-overlay "etaf" nil nil)
;; Remove named root-layer overlay KEY (or all overlays when KEY is nil) in
;; mounted RUNTIME and return the number removed.  Forbidden during rendering.
;;
;; Function: etaf-runtime-set-key-layer (runtime key entries &optional label priority)
;;;###autoload (autoload 'etaf-runtime-set-key-layer "etaf" nil nil)
;; Register or replace extension key layer KEY on mounted RUNTIME.  ENTRIES is
;; a list of `(KEY-DESC COMMAND [LABEL])' items; nil removes KEY.  Resolved
;; strictly below Host `:keys' and framework defaults, outside local/modal
;; boundaries.  Reserved keys signal `etaf-runtime-error'.  Returns active key
;; descriptions.  Forbidden during rendering.
;;
;; Function: etaf-runtime-clear-key-layer (runtime &optional key)
;;;###autoload (autoload 'etaf-runtime-clear-key-layer "etaf" nil nil)
;; Remove extension key layer KEY (or all when nil) from mounted RUNTIME and
;; return the count removed.  Forbidden during rendering.
;;
;; Function: etaf-runtime-set-dismiss-handler (runtime handler)
;;;###autoload (autoload 'etaf-runtime-set-dismiss-handler "etaf" nil nil)
;; Set mounted RUNTIME's fallback Escape dismiss HANDLER (function or nil).
;; Inner Host `:on-dismiss' callbacks and scope boundaries still take priority;
;; native `C-g' stays unbound.
;;
;; Function: etaf-runtime-set-host-presentation (runtime host-id key spec)
;;;###autoload (autoload 'etaf-runtime-set-host-presentation "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-set-host-presentations "etaf" nil nil)
;; Apply a list of `(HOST-ID . SPEC)' presentation UPDATES owned by KEY in
;; mounted RUNTIME in one atomic Ebox flush without firing
;; `etaf-runtime-after-commit-functions'.  Multiple keys coexist on the same
;; Host.  Unknown or unmounted HOST-IDs are skipped.  Return the number of
;; Hosts updated.  Invalid arguments signal `etaf-runtime-error'.  Forbidden
;; during rendering.
;;
;; Function: etaf-runtime-clear-presentations (runtime &optional key)
;;;###autoload (autoload 'etaf-runtime-clear-presentations "etaf" nil nil)
;; Remove attached presentations in mounted RUNTIME in one Ebox flush.  When
;; KEY is non-nil, clear only entries owned by KEY while keeping other owners
;; intact; otherwise clear all and restore every Host.  Return the number of
;; Hosts updated.  Forbidden during rendering.
;;
;; Function: etaf-runtime-list ()
;;;###autoload (autoload 'etaf-runtime-list "etaf" nil nil)
;; Return a list of all currently mounted live ETAF Runtimes ordered by mount
;; identity.
;;
;; Function: etaf-runtime-inspect-tree (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-inspect-tree "etaf" nil nil)
;; Return mounted RUNTIME's unified Component and Host tree as read-only data.
;; RUNTIME defaults to the active or current-buffer Runtime.  Each node carries
;; `:kind' (`component' or `host'), `:id', metadata and `:children'; transient
;; surfaces and presentation companions are excluded.  An unmounted Runtime
;; signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-host-id-at (runtime &optional position)
;;;###autoload (autoload 'etaf-runtime-host-id-at "etaf" nil nil)
;; Return `(INNERMOST-HOST-ID ... ROOT-HOST-ID)' at POSITION in mounted RUNTIME,
;; or nil when no Host covers POSITION (default point).  Presentation companion
;; nodes resolve to their owning application Host.  An unmounted Runtime signals
;; `etaf-runtime-error'.
;;
;; Function: etaf-runtime-inspect-host (runtime host-id)
;;;###autoload (autoload 'etaf-runtime-inspect-host "etaf" nil nil)
;; Return detailed read-only inspection snapshot for integer HOST-ID in mounted
;; RUNTIME, or nil when absent.  Computes box metrics, on-demand ECSS cascade
;; provenance and exact painted row spans without mutating buffers or caches.
;; Invalid arguments or an unmounted Runtime signal `etaf-runtime-error'.
;;
;; Function: etaf-runtime-inspect-component (runtime instance-id)
;;;###autoload (autoload 'etaf-runtime-inspect-component "etaf" nil nil)
;; Return detailed read-only snapshot for integer Component INSTANCE-ID in
;; mounted RUNTIME, or nil when absent.  Includes props, named bindings with
;; reactive metadata, Context bindings, local refs and render count.  Invalid
;; arguments or an unmounted Runtime signal `etaf-runtime-error'.
;;
;; Function: etaf-runtime-set-component-binding (runtime instance-id binding-name new-value)
;;;###autoload (autoload 'etaf-runtime-set-component-binding "etaf" nil nil)
;; Write NEW-VALUE to writable `etaf-ref' BINDING-NAME of Component INSTANCE-ID
;; in mounted RUNTIME and return t.  Signals `etaf-runtime-error' when RUNTIME
;; is unmounted, INSTANCE-ID or BINDING-NAME is unknown, or the binding is not a
;; writable `etaf-ref'.  Forbidden during rendering.
;;
;; Function: etaf-runtime-inspect-focus (runtime)
;;;###autoload (autoload 'etaf-runtime-inspect-focus "etaf" nil nil)
;; Return detached focus, region and effective key-scope diagnostics for mounted
;; RUNTIME.  An unmounted Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-commit-summary (runtime)
;;;###autoload (autoload 'etaf-runtime-commit-summary "etaf" nil nil)
;; Return a lightweight summary plist of mounted RUNTIME's latest commit with
;; `:rev', `:new-instances', `:updated-instances', `:retired-instances' and
;; `:update-report'.  An unmounted Runtime signals `etaf-runtime-error'.
;;
;; Function: etaf-runtime-instances (x)
;;;###autoload (autoload 'etaf-runtime-instances "etaf" nil nil)
;; Access slot "instances" of `etaf-runtime' struct X.
;;
;;
;; Function: etaf-runtime-mounted-p (x)
;;;###autoload (autoload 'etaf-runtime-mounted-p "etaf" nil nil)
;; Access slot "mounted-p" of `etaf-runtime' struct X.
;;
;;
;; Function: etaf-runtime-refit (runtime viewport-width &optional viewport-height)
;;;###autoload (autoload 'etaf-runtime-refit "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-viewport "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-image-kitty-available-p "etaf" nil nil)
;; Return a capability plist (:cell-width :cell-height :local) when FRAME
;; supports Kitty terminal graphics, or nil otherwise.  Applications sizing
;; `image' Hosts on compliant text terminals use `:cell-width' and
;; `:cell-height' to preserve aspect ratio without depending on Ebox directly.
;;
;; Function: etaf-image-kitty-stream-create (columns rows &optional frame)
;;;###autoload (autoload 'etaf-image-kitty-stream-create "etaf" nil nil)
;; Create a Kitty virtual placement stream for COLUMNS by ROWS cells on FRAME,
;; returning an opaque stream handle or nil when Kitty terminal graphics are
;; unavailable.
;;
;; Function: etaf-image-kitty-stream-grid (stream)
;;;###autoload (autoload 'etaf-image-kitty-stream-grid "etaf" nil nil)
;; Return an owned Unicode placeholder grid string for Kitty STREAM.
;;
;; Function: etaf-image-kitty-stream-present (stream bytes width height &optional format)
;;;###autoload (autoload 'etaf-image-kitty-stream-present "etaf" nil nil)
;; Present one frame of BYTES (WIDTH by HEIGHT, optional FORMAT `rgb24',
;; `rgba32', `png', or file-backed `rgb24-file', `rgba32-file', `png-file')
;; into Kitty STREAM in place without modifying Emacs buffers.
;;
;; Function: etaf-image-kitty-stream-destroy (stream)
;;;###autoload (autoload 'etaf-image-kitty-stream-destroy "etaf" nil nil)
;; Destroy Kitty STREAM and release its image resources on its terminal.
;;
;; Function: etaf-display-capabilities (&optional frame-or-runtime)
;;;###autoload (autoload 'etaf-display-capabilities "etaf" nil nil)
;; Return unified display capability facts for FRAME-OR-RUNTIME as a fresh
;; plist (`:tier', `:graphic', `:gpu', `:kitty', `:pixels', `:pixel-stream',
;; `:svg', `:child-frame', `:cell-width', `:cell-height', `:ascent',
;; `:density', `:local').  Reactive to display changes when read for a mounted
;; Runtime, and usable outside a Runtime by falling back to the selected frame.
;;
;; Function: etaf-display-metrics (&optional runtime)
;;;###autoload (autoload 'etaf-display-metrics "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-runtime-window-viewport "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-string-pixel-width "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-toggleable "etaf" nil nil)
;; Return a Behavior converting ATTRIBUTES into a toggleable press action.
;;
;; `:value' and `:on-change' configure the action; all other attributes remain
;; part of the returned Behavior.
;;
;; Function: etaf-draggable-controlled (read on-change &key axis delta on-start on-move on-end on-cancel)
;;;###autoload (autoload 'etaf-draggable-controlled "etaf" nil nil)
;; Return a controlled drag Behavior for aggregate geometry state.  READ returns
;; a plist with :x/:y facts; ON-CHANGE receives the next detached plist.  AXIS
;; selects x, y or both.  DELTA converts Ebox pixel movement to caller units.
;; The Behavior retains only a transient gesture origin.  Construct the
;; Behavior once in a retained `:bindings' owner (or another retained owner),
;; not inside `:render': a render-created closure is a new handler identity and
;; cannot carry an active gesture across a parent projection.
;;
;; Function: etaf-resizable-controlled (read on-change &key edges min-width max-width min-height max-height delta on-start on-resize on-end on-cancel)
;;;###autoload (autoload 'etaf-resizable-controlled "etaf" nil nil)
;; Return a controlled resize Behavior for aggregate :x/:y/:width/:height
;; state.  EDGES defaults to right and bottom; READ supplies the current
;; numeric geometry and ON-CHANGE receives the next detached geometry plist.
;; Bounds and DELTA conversion are applied before the callback.  The Behavior
;; does not retain persistent application geometry.  Construct it once in a
;; retained `:bindings' owner when a parent may render during a gesture; a
;; render-created closure intentionally starts a fresh Behavior lifecycle.
;;
;; Function: etaf-draggable (&key x y axis delta on-start on-move on-end on-cancel)
;;;###autoload (autoload 'etaf-draggable "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-resizable "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-transient-space-borrowed-p "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-unmount "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-host-ref-row-spans "etaf" nil nil)
;; Return the committed Ebox `(ROW BEG END)' row spans of HOST-REF in mounted
;; RUNTIME, or nil when HOST-REF is absent or not laid out.
;;
;; Function: etaf-host-ref-geometry (runtime host-ref)
;;;###autoload (autoload 'etaf-host-ref-geometry "etaf" nil nil)
;; Return the committed layout geometry plist (`:x', `:y', `:width', `:height')
;; of HOST-REF in mounted RUNTIME, or nil when absent or not laid out.
;;
;; Function: etaf-runtime-overlay-active-p (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-overlay-active-p "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-canvas-cell "etaf" nil nil)
;; Return the cell the canvas draws as (CHAR-WIDTH . LINE-HEIGHT) pixels.
;; A canvas resolves `ch' and `lh' with this cell, so a layout that turns
;; pixels into cells divides by it rather than by the frame's face.
;;
;; Function: etaf-canvas-columns (&optional runtime)
;;;###autoload (autoload 'etaf-canvas-columns "etaf" nil nil)
;; Return how many whole cells wide RUNTIME's canvas viewport is.
;; A reactive read: a render that fits its layout this way reruns when the
;; viewport or the cell changes.
;;
;; Function: etaf-fit-columns (available preferred minimum &optional gap)
;;;###autoload (autoload 'etaf-fit-columns "etaf" nil nil)
;; Return (:across N :item W :offset O) fitting AVAILABLE canvas cells.
;; Items want PREFERRED cells and keep at least MINIMUM, GAP defaults to 3;
;; a column is added only while every item keeps its minimum, and OFFSET is
;; the cells to leave on one side so the remainder is symmetric.
;;
;; Function: etaf-viewport ()
;;;###autoload (autoload 'etaf-viewport "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-keymap-define-entries "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-portal-register-host "etaf" nil nil)
;; Register HOST-FUNCTION as the Portal adapter for symbol TARGET (`child-frame',
;; etc.), or unregister when HOST-FUNCTION is nil.
;;
;; Function: etaf-portal-host (target)
;;;###autoload (autoload 'etaf-portal-host "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-observer-with-stage "etaf" nil nil 'macro)
;; Execute BODY as an observed PROVIDER STAGE with optional METADATA plist.
;; Zero-overhead direct execution when no Runtime observer is active.
;;
;; Function: etaf-theme-value (key &optional default)
;;;###autoload (autoload 'etaf-theme-value "etaf" nil nil)
;; Return Theme property KEY from inherited defaults, or DEFAULT.
;;
;; Function: etaf-runtime-ext-get (runtime key)
;;;###autoload (autoload 'etaf-runtime-ext-get "etaf" nil nil)
;; Return the extension value stored under symbol KEY on RUNTIME, or nil.
;;
;; Function: etaf-runtime-ext-put (runtime key value)
;;;###autoload (autoload 'etaf-runtime-ext-put "etaf" nil nil)
;; Store extension VALUE under symbol KEY on RUNTIME and return VALUE.
;;
;; Function: etaf-runtime-ext-rem (runtime key)
;;;###autoload (autoload 'etaf-runtime-ext-rem "etaf" nil nil)
;; Remove extension entry KEY from RUNTIME and return nil.
;;
;; Function: etaf-register-renderer (name driver)
;;;###autoload (autoload 'etaf-register-renderer "etaf" nil nil)
;; Register or unregister renderer DRIVER plist under symbol NAME.
;; DRIVER keys: `:available-p', `:auto-p', `:init', `:commit', `:flush',
;; `:unmount'.  Pass nil DRIVER to unregister.
;;
;; Function: etaf-renderer (name)
;;;###autoload (autoload 'etaf-renderer "etaf" nil nil)
;; Return the registered renderer driver plist for symbol NAME, or nil.
;;
;; Function: etaf-runtime-set-header-line (runtime owner priority format)
;;;###autoload (autoload 'etaf-runtime-set-header-line "etaf" nil nil)
;; Claim RUNTIME's `header-line-format' for symbol OWNER at integer PRIORITY.
;; Higher priority wins (`sticky' = 10, `portal' = 50, `pip' = 90).  Restores
;; lower layers or the original buffer `header-line-format' when released.
;;
;; Function: etaf-runtime-clear-header-line (runtime owner)
;;;###autoload (autoload 'etaf-runtime-clear-header-line "etaf" nil nil)
;; Release symbol OWNER's header-line claim on RUNTIME and restore lower layers.
;;
;; Function: etaf-runtime-require-mounted (&optional runtime)
;;;###autoload (autoload 'etaf-runtime-require-mounted "etaf" nil nil)
;; Return mounted RUNTIME, the active Runtime or the current buffer's Runtime.
;; Signals `etaf-runtime-error' when none is mounted.
;;
;; Function: etaf-runtime-host-node (runtime ref)
;;;###autoload (autoload 'etaf-runtime-host-node "etaf" nil nil)
;; Return the committed Ebox node of RUNTIME's Host REF, or nil.
;;
;; Function: etaf-runtime-node-host-ref (runtime node)
;;;###autoload (autoload 'etaf-runtime-node-host-ref "etaf" nil nil)
;; Return the reference of RUNTIME's nearest registered Host at or above NODE.
;;
;; Function: etaf-runtime-handler-for (runtime host-ref)
;;;###autoload (autoload 'etaf-runtime-handler-for "etaf" nil nil)
;; Return HOST-REF's event handlers in RUNTIME as ((KIND . FUNCTION) ...).
;;
;; Function: etaf-runtime-host-ancestor-refs (runtime host-ref)
;;;###autoload (autoload 'etaf-runtime-host-ancestor-refs "etaf" nil nil)
;; Return the semantic Host references above HOST-REF in RUNTIME, nearest first.
;;
;; Function: etaf-runtime-sorted-host-refs (runtime table)
;;;###autoload (autoload 'etaf-runtime-sorted-host-refs "etaf" nil nil)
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
;;;###autoload (autoload 'etaf-keys-rebuild-base-maps "etaf" nil nil)
;; Rebuild `etaf-base-map' and refresh keymap stacks across mounted Runtimes.
;;
;; Function: etaf-keys-sync (runtime &optional force)
;;;###autoload (autoload 'etaf-keys-sync "etaf" nil nil)
;; Synchronize mounted RUNTIME's composed keymap stack.
;;
;; Function: etaf-keys-bind-fallback (map key command)
;;;###autoload (autoload 'etaf-keys-bind-fallback "etaf" nil nil)
;; Bind KEY in MAP to COMMAND only when no lower buffer map claims KEY.
;;
;; Function: etaf-keys-chain (runtime &optional from)
;;;###autoload (autoload 'etaf-keys-chain "etaf" nil nil)
;; Return RUNTIME's active Host ref chain from FROM (or focus/point) outward.
;;
;; Function: etaf-keys-boundary-p (runtime ref)
;;;###autoload (autoload 'etaf-keys-boundary-p "etaf" nil nil)
;; Return non-nil when Host REF is a `:focus-scope' boundary in RUNTIME.
;;
;; Function: etaf-keys-scope-root (runtime &optional from)
;;;###autoload (autoload 'etaf-keys-scope-root "etaf" nil nil)
;; Return the Ebox root node of RUNTIME's active keyboard scope from FROM.
;;
;; Function: etaf-keys-scope-stops (runtime)
;;;###autoload (autoload 'etaf-keys-scope-stops "etaf" nil nil)
;; Return engine-ordered Ebox focus stop nodes inside RUNTIME's active scope.
;;
;; Function: etaf-keys-dismiss-ref (runtime chain)
;;;###autoload (autoload 'etaf-keys-dismiss-ref "etaf" nil nil)
;; Return the nearest enabled Host ref in CHAIN with `:on-dismiss' in RUNTIME.
;;
;; Function: etaf-keys-run (runtime ref command)
;;;###autoload (autoload 'etaf-keys-run "etaf" nil nil)
;; Execute COMMAND for Host REF in mounted RUNTIME inside an event batch.
;;
;; Function: etaf-keys-scope-info (runtime)
;;;###autoload (autoload 'etaf-keys-scope-info "etaf" nil nil)
;; Return RUNTIME's active composed keymap scope info plist.
;;
;; Function: etaf-keys-keymap-metadata (map &optional sym)
;;;###autoload (autoload 'etaf-keys-keymap-metadata "etaf" nil nil)
;; Return recorded help metadata plist `(:name :group :entries)' for MAP or SYM.
;;
;; Function: etaf-keys-resolve-binding-key (runtime entry)
;;;###autoload (autoload 'etaf-keys-resolve-binding-key "etaf" nil nil)
;; Resolve effective key string or vector for key ENTRY in RUNTIME, or nil.
;;
;; Function: etaf-keys-reserved-events ()
;;;###autoload (autoload 'etaf-keys-reserved-events "etaf" nil nil)
;; Return event vectors reserved against extension key layers and input maps.
;;
;; Function: etaf-runtime-key-layers (runtime)
;;;###autoload (autoload 'etaf-runtime-key-layers "etaf" nil nil)
;; Return registered extension key layers alist on RUNTIME.
;;
;; Function: etaf-runtime-active-keymap (runtime)
;;;###autoload (autoload 'etaf-runtime-active-keymap "etaf" nil nil)
;; Return RUNTIME's currently composed active keymap, or nil.
;;
;; Hook: etaf-inspect-value-preview-functions
;; Abnormal hook `(VALUE)' returning a preview string for custom runtime types.
;;
;; Hook: etaf-inspect-binding-format-functions
;; Abnormal hook `(NAME VALUE)' returning an inspection plist for custom bindings.
;;
;; Variable: etaf-inspect-help-data-function
;; Optional function `(RUNTIME)' supplying keyboard help data for focus inspection.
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
      (add-to-list 'load-path lisp-dir))))

(require 'etaf-view)
(require 'etaf-measure)
(require 'etaf-compiler)
(require 'etaf-component)
(require 'etaf-reactive)
(require 'etaf-observer)
(require 'etaf-context)
(require 'etaf-runtime)
(require 'etaf-error-boundary)
(require 'etaf-portal)
(require 'etaf-behavior)
(require 'etaf-controlled-behavior)
(require 'etaf-events)
(require 'etaf-keys)
(require 'etaf-performance)
(require 'etaf-viewport)
(require 'etaf-inspect)

(provide 'etaf)
;;; etaf.el ends here
