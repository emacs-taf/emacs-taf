# Keyboard

Every interaction has a keyboard path, and the framework's rule is that applications declare structure rather than key handlers. A Host lists its keys with the `:keys` property; direction behavior is declared with `:on-direction`; focus navigation and dismissal are framework keys that only need an entry point on the Host. This chapter describes the scoped key layer: how `:keys` resolves against focus and point, the framework-reserved keys, the two direction schemes and their handler chain, Escape dismissal, the help and palette surfaces, the Ebox buffer mode and its map, the native keymap primitive, and how the layer is built. [Hosts](hosts.md#property-keys) defines the `:keys` property and [Events](events.md#property-on-dismiss) defines `:on-dismiss`; [Focus](focus.md) defines the navigation the frame keys perform.

## Host keys

<!-- index: :keys; key binding; labelled key -->

A Host declares keyboard commands with `:keys`, a list of `(KEY COMMAND [LABEL])` entries. KEY is a `kbd` string or a key vector, COMMAND is a function called with no arguments (interactively when it is a command), and the optional LABEL names the command in the help buffer and the palette. The entries of a Host and its ancestors form its key scope: a key works while the scope's entry point — focus, or point when nothing is focused or point moved out of the focused Host — lies inside the Host.

Commands run exactly like keymap bindings, outside any batch: each write publishes on its own, so a command may move point to, focus or begin editing a Host it just revealed. Wrap several writes in `etaf-batch` when they should publish together. This is what lets a key command both reveal and act on new content in one press.

Several Hosts may declare the same key at different depths. The nearest one wins, and a disabled Host contributes none of its own entries while the search continues outward, so disabling an inner control falls back to the container's binding rather than losing the key. Component root `:keys` place the caller's entries first, per [Hosts](hosts.md#property-keys).

## Key resolution order

<!-- index: key resolution; key chain; fall-through; native input -->

When a key is pressed in a Runtime buffer, the layer resolves it in a fixed order.

1. The scope chain starts at the focused Host while point lies inside the focused Host or its subtree; otherwise it starts at the Host at point. A pointer event, such as a wheel turn or a click bound in `:keys`, starts at the Host under the pointer instead. When the innermost visible modal scope does not contain that Host, the chain starts at the modal Host instead.
2. The Host and its ancestors are searched from nearest to farthest for a matching `:keys` entry, stopping after the first `:focus-scope modal` Host, so keys outside an open dialog are unreachable. Disabled Hosts contribute nothing. The first matching entry wins, with one exception: RET activates the nearest enabled Host with a press handler when that Host is nearer than the Host whose RET entry was found, so a root RET entry acts on the application's own selection without stealing RET from a focused button.
3. Without a Host entry the framework keys apply: Tab and S-Tab cycle [workspace panes](region-navigation.md#cycling-panes) or focus stops, Escape dismisses the nearest `:on-dismiss` Host, the direction keys run `etaf-direction`, `?` opens `etaf-help`, and Home/End reach group or scope edges.
4. Anything still unbound falls through to the buffer's other keymaps. While a native input session is editing, every key falls through so the session's own editing commands win.

A Host key therefore shadows the buffer's binding of the same key, and an open modal scope also swallows unbound printing keys instead of letting them reach the application behind it. Sequence prefixes are shared: a Host may bind `C-c C-u` while the buffer's mode map keeps `C-c C-k`, and one key cannot both run a command and start a sequence anywhere in the same Runtime.

## Framework keys

<!-- index: reserved keys; keymap validation -->

The framework owns Escape, `M-g`, `C-g`, `?`, Tab and the direction keys. An application cannot bind them through `:keys`; direction behavior is expressed with `:on-direction` instead, and `C-g` keeps Emacs's native keyboard quit semantics. The reserved set is fixed by the key layer, not by a mutable variable, so a component can check a caller-supplied keymap before using it.

#### Function: etaf-keymap-reserved-events (keymap)

Return the framework-reserved events bound at the top level of KEYMAP.

**Arguments.** KEYMAP is a keymap, or nil.

**Semantics.** Each top-level binding of KEYMAP is compared against the reserved set, and the conflicting event vectors are returned in binding order. Component authors call it while validating a caller-supplied `:keymap` so that a component cannot shadow Escape, the region selector entry (`M-g`), native quit (`C-g`), the help key (`?`), Tab or the direction keys. A keymap that binds other keys, however many, is free of conflicts.

**Returns.** A list of event vectors, or nil when KEYMAP is nil, is not a keymap, or conflicts with nothing.

**Errors.** None; a non-keymap argument is a nil result.

**Example.** `(etaf-keymap-reserved-events (ebox-keymap-create :bindings '(("TAB" #'ignore))))` ⇒ `([tab])`

**See also.** `:keys`, `:on-direction`, [Events](events.md#property-on-dismiss).

## Direction

<!-- index: direction; :on-direction; direction scheme; separator step -->

Direction keys belong to the framework, but the meaning of "down" at a given Host is application policy. A Host declares that policy with `:on-direction`; the layer runs the nearest declaration, then gives a focused separator or slider its step, then moves focus, and finally scrolls the viewport when nothing else could move.

#### Property: :on-direction

The handler that decides what a direction means for a Host.

**Arguments.** A function of one argument, the direction symbol `up`, `down`, `left` or `right`, or nil.

**Semantics.** The nearest Host in the scope chain with a handler answers for a direction key. The handler returns one of three symbols: `handled` and `hold` stop there and keep focus where it is, while `release` passes the direction on to the separator step, region movement and spatial movement below. A handler is the declaration a grid, slider, carousel or editor uses to consume arrow keys without binding them. It runs before any focus movement, and the chain is the same focus-aware scope the key layer uses, so leaking directions into a nested editing Host only takes a handler there.

**Returns.** The return value must be `handled`, `hold` or `release`; it is ignored otherwise except for the error below.

**Errors.** `error→ etaf-renderer-error` at commit when the value is not a function or nil; `error→ etaf-event-error` when the handler returns something else, with the message naming the returned value and the expected symbols.

**Example.** `(box :on-direction (lambda (direction) (when (eq direction 'down) (next-line) 'handled)) ...)`

**See also.** `etaf-direction`, `etaf-direction-scheme`.

#### Function: etaf-direction (direction &optional runtime)

Move DIRECTION in mounted RUNTIME and return the focused Host reference.

**Arguments.** DIRECTION is `up`, `down`, `left` or `right`. RUNTIME defaults to the active Runtime.

**Semantics.** The order is fixed. First the nearest `:on-direction` handler in scope runs; `handled` and `hold` return the current focus unchanged, and `release` continues. Then a focused Host with role `separator` or `slider` and an `:on-drag` steps one cell along its `:aria-orientation`, reported as a keyboard drag gesture: a `vertical` element, a vertical rule, steps sideways and a `horizontal` element steps up and down. Then focus moves inside the surrounding region, entering the adjacent region at its edge when there is one, as [Region Navigation](region-navigation.md#adjacency) describes. Without a surrounding region the Ebox spatial movement applies, and when that finds no stop the viewport scrolls one step for down and up. Without focus the Host at point answers, so a reader keeps the key semantics of its rows. This is the function the arrow keys and, under the `vim` scheme, `h`/`j`/`k`/`l` run.

**Returns.** The focused Host reference; nil when nothing moved.

**Errors.** `error→ etaf-event-error` with `"Unknown direction %S"` for another direction, and for an invalid `:on-direction` return value; `error→ etaf-render-side-effect-error` when called during rendering; `error→ etaf-runtime-error` when the Runtime is not mounted.

**Example.** `(etaf-direction 'down runtime)`

**See also.** `:on-direction`, `etaf-direction-scheme`, `etaf-drag-step`.

#### Variable: etaf-direction-scheme

Direction scheme of the key layer: `arrows` (default) or `vim`.

**Semantics.** Under `arrows` the physical arrow keys run `etaf-direction` and `h`, `j`, `k` and `l` remain ordinary application keys. Under `vim` those four letters additionally act as directional fallbacks below explicit application and pane bindings in navigation state. Customizing the option immediately updates mounted Runtimes.

**Returns.** Not applicable; the variable holds the current scheme symbol.

**See also.** `etaf-direction`, `:on-direction`.

#### Macro: etaf-define-keymap (name &rest body)

Define static native Emacs keymap NAME with single-source help metadata.

**Arguments.** Leading `:parent`, `:group` and `:doc` keywords configure inheritance and the section heading shown in `etaf-help`; remaining `(KEY COMMAND [LABEL])` forms bind named interactive commands directly on NAME.

**Semantics.** Produces a standard native Emacs keymap compatible with `C-h k` and `keymap-set` while recording authoring order and readable labels for `etaf-help` and `etaf-palette`.

**Returns.** NAME.

**See also.** `etaf-keymap-define-entries`, `etaf-base-map`, `:keymap`, `etaf-help`.

#### Function: etaf-keymap-define-entries (map name group parent entries)

Populate sparse keymap MAP in place with ENTRIES and record help metadata under NAME and GROUP, optionally inheriting from PARENT.

**Arguments.** MAP is a keymap to populate in place. NAME is MAP's variable symbol (or nil). GROUP is a section heading string for help reflection. PARENT is an optional parent keymap. ENTRIES is a list of `(KEY COMMAND [LABEL])` specs where KEY is a key string, vector, or standard action slot keyword.

**Semantics.** Clears existing entries in MAP, binds each command interactively, sets PARENT when it is a keymap, and records the ordered entry metadata for `etaf-help` and `etaf-palette`.

**Returns.** MAP.

**Errors.** `error→ wrong-type-argument` when MAP is not a keymap.

**See also.** `etaf-define-keymap`, `etaf-base-map`, `etaf-help`.

#### Variable: etaf-base-map

Lowest-priority base keymap inherited by ETAF workspace buffers. Reserves zero letters or digits against application or pane keymaps.

**Semantics.** Supplies framework-level navigation defaults (`Tab` / `S-Tab` pane cycling, arrows, `RET`, `Esc`, `?`, `:`, `M-f`, `C-c v`) below modal, pane, and application keymaps so applications remain free to bind any printing key.

**See also.** `etaf-define-keymap`, `:keymap`.

#### Variable: etaf-key-help-open

Key sequence opening read-only in-buffer `etaf-help`, or nil to disable (default `"?"`).

**Semantics.** Reconfiguring this user option moves the framework-reserved help entry key and immediately updates active Runtime keymaps.

**See also.** `etaf-help`, `etaf-base-map`.

#### Variable: etaf-key-standard-actions

Alist mapping standard semantic action slot keywords (`:refresh`, `:theme`, `:search`, `:close`, `:palette`, `:actions`) to default key sequences, or nil to leave a slot unbound.

**Semantics.** Applications may declare semantic slots such as `(:refresh my-refresh "Refresh")` inside Host `:keys` instead of hardcoding disparate key strings. Defaults bind `:refresh` to `"g"`, `:theme` to `"T"`, `:search` to `"/"`, `:close` to `"q"`, `:palette` to `":"`, and `:actions` to `"."`, and synthesize readable labels when omitted. Changing this option immediately updates mounted Runtime keymaps, while unbound slots remain reachable via `etaf-palette`.

**See also.** `etaf-key-app-overrides`, `etaf-palette`, `:keys`.

#### Variable: etaf-key-app-overrides

User key remapping alist of `(SCOPE . RULES)` applied across ETAF applications (default nil).

**Semantics.** SCOPE is an application `:meta` `:app` symbol or `t` for all ETAF applications; app-specific entries take precedence over `t`. Each rule `(MATCH . NEW-KEY)` matches a standard slot keyword (such as `:refresh`), an original key sequence string, or a command symbol, and maps it to a replacement `kbd` string/vector or nil to unbind the key while keeping the command accessible in `etaf-palette`. Overrides colliding with framework-reserved keys are ignored.

**See also.** `etaf-key-standard-actions`, `etaf-palette`, `:keys`.

#### Variable: etaf-key-control-directions

Whether `C-n`, `C-p`, `C-b` and `C-f` route through `etaf-direction` when unbound by the application (default `t`).

**Semantics.** Keeps Emacs-native cursor-motion chords consistent both inside and outside `:focus-scope local` and `modal` boundaries while still yielding to explicit Host `:keys`.

**See also.** `etaf-direction`, `:on-direction`.

#### Variable: etaf-key-edit-submit

Key sequence submitting an active `etaf-text-input` editing session (default `"C-c C-c"`).

**Semantics.** Read dynamically when opening a field session alongside `Ctrl+Return` (and `RET` on single-row fields).

**See also.** `etaf-key-edit-cancel`, `etaf-text-input`.

#### Variable: etaf-key-edit-cancel

Key sequence cancelling an active `etaf-text-input` editing session and restoring its activation snapshot (default `"C-c C-k"`).

**Semantics.** Escape leaves a field keeping its draft; this option cancels and restores the pre-edit value.

**See also.** `etaf-key-edit-submit`, `etaf-text-input`.

#### Variable: etaf-palette-providers

List of provider functions supplying extra command candidates to `etaf-palette`.

**Semantics.** Each function takes one argument, RUNTIME, and returns a list of `(LABEL ANNOTATION FUNCTION)` triples. Providers are consulted outside `:focus-scope local` and `modal` boundaries so extension packages surface their commands inside the single unified `etaf-palette`.

**See also.** `etaf-palette`.

#### Function: etaf-action-menu (title actions &optional runtime target-ref)

Open a compact single-key mnemonic action menu with TITLE and ACTIONS (`(KEY LABEL COMMAND [:danger BOOL])` entries).

**Arguments.** TITLE is a header string. ACTIONS is a list of `(KEY LABEL COMMAND ...)` entries where KEY is a single mnemonic character string, LABEL is the display string, COMMAND is a zero-argument function, and optional `:danger t` marks destructive actions. RUNTIME defaults to the active or current-buffer Runtime; TARGET-REF optionally records the Host ref owning the menu.

**Semantics.** Displays a compact transient action strip and installs a transient keymap that runs matching mnemonic keys immediately and dismisses cleanly on Escape without disturbing outer modals.

**Returns.** Non-nil when opened, nil when ACTIONS is empty.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**See also.** `etaf-action-menu-close`, `etaf-item-actions-open`.

#### Function: etaf-action-menu-close (&optional runtime)

Close any active `etaf-action-menu` on RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Returns.** Non-nil when an active action menu was closed, nil otherwise.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**See also.** `etaf-action-menu`.

#### Function: etaf-item-actions-open (host-ref &optional runtime)

Open Layer 3 item actions for committed HOST-REF in mounted RUNTIME.

**Arguments.** HOST-REF is a committed Host reference declaring `:item-actions`. RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Focuses HOST-REF, remembers the previous focus target, switches `1` through `9` exclusively to HOST-REF's `:item-actions` entries, prioritizes Escape to close Layer 3 before outer `:on-dismiss`, and triggers a cue flash.

**Returns.** Non-nil when Layer 3 opened, or nil when HOST-REF declares no actions.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-item-actions-open-current (&optional runtime)

Open Layer 3 `:item-actions` on the nearest focused Host in RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Walks the active keyboard scope chain from focus (or point) outward until a Host declaring `:item-actions` is found, then delegates to `etaf-item-actions-open`. Interactive command bound by the `:actions` standard slot (default `"."`).

**Returns.** The Host ref whose actions opened, or nil when no ancestor declares `:item-actions`.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-item-actions-open 'track-1 runtime)`

**See also.** `etaf-item-actions-close`, `etaf-item-actions-trigger`, `:item-actions`.

#### Function: etaf-item-actions-close (&optional runtime restore-focus)

Close any active Layer 3 item-action strip in mounted RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime. When RESTORE-FOCUS is non-nil, restores focus to the Host remembered before Layer 3 opened.

**Semantics.** Releases exclusive `1..9` ownership back to the enclosing region, updates the compiled key table and cue snapshot, and leaves outer modal or view state untouched.

**Returns.** Non-nil when an active Layer 3 strip was closed, nil otherwise.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-item-actions-close runtime t)`

**See also.** `etaf-item-actions-open`, `etaf-item-actions-active-target`.

#### Function: etaf-item-actions-active-target (&optional runtime)

Return the Host reference currently owning Layer 3 item actions in RUNTIME, or nil.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Returns nil when no Layer 3 action strip is open.

**Returns.** A Host reference or nil.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-item-actions-active-target runtime)`

**See also.** `etaf-item-actions-open`, `etaf-item-actions-close`.

#### Function: etaf-item-actions-trigger (key-or-digit &optional runtime)

Trigger KEY-OR-DIGIT in RUNTIME's currently open action menu.

**Arguments.** KEY-OR-DIGIT is either a mnemonic key string (such as `"x"`) or a 1-based integer index. RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Looks up the matching entry on the active action menu, closes the menu, and invokes the action command outside any batch.

**Returns.** Non-nil when a matching action ran, nil otherwise.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-item-actions-trigger "x" runtime)`

**See also.** `etaf-action-menu`, `etaf-item-actions-open`, `etaf-item-actions-close`.

#### Variable: etaf-key-quick-jump

Key sequence that triggers built-in scoped quick-jump hints (`"M-f"` by default, or nil to disable).

**Semantics.** Bound as a non-reserved navigation fallback below Host `:keys` and extension key layers so applications or hint extensions can override it cleanly.

**See also.** `etaf-quick-jump`, `etaf-key-quick-jump-alphabet`.

#### Variable: etaf-key-quick-jump-alphabet

String of lowercase home-row characters used to generate prefix-free hint codes for `etaf-quick-jump` (default `"asdfghjklqwertyuiop"`).

**See also.** `etaf-quick-jump`.

#### Variable: etaf-key-caret-toggle

Key sequence toggling read-only Emacs text cursor (`caret`) state (`"C-c v"` by default, or nil to disable).

**Semantics.** Bound as a non-reserved navigation fallback so applications can override it when needed. Clicking selectable non-control text enters the same `caret` state automatically.

**See also.** `etaf-caret-enter`, `etaf-caret-exit`, `etaf-caret-toggle`, `etaf-caret-active-p`.

#### Variable: etaf-key-palette-open

Key sequence opening the unified `etaf-palette` command palette (`":"` by default, or nil to disable).

**Semantics.** Bound as a non-reserved navigation fallback below Host `:keys` and extension key layers.

#### Variable: etaf-key-focus-echo

When non-nil (default `t`), moving keyboard focus onto a Host with a string `:help-echo` displays that hint quietly in the echo area without appending to `*Messages*`.

#### Variable: etaf-key-auto-ascii-on-navigation

When non-nil (default `t`), transitioning back into `navigation` state automatically deactivates active Emacs input methods (and switches macOS input source to ASCII when `mac-select-input-source` is available) so single-key shortcuts stay responsive.

**See also.** `etaf-key-navigation-enter-hook`.

#### Hook: etaf-key-navigation-enter-hook

Abnormal hook run with one argument, RUNTIME, whenever keyboard state transitions into `navigation` (for example after committing or cancelling inline text input or ending raw passthrough).

**See also.** `etaf-key-auto-ascii-on-navigation`.

#### Function: etaf-quick-jump (&optional pane-only runtime)

Overlay prefix-free quick-jump hint badges over every visible interactive Host inside RUNTIME's active modal scope.

**Arguments.** When PANE-ONLY (prefix argument interactively) is non-nil and an active pane exists, restrict labels to that pane. RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Generates prefix-free home-row codes, renders floating badges using `:ui-cue-flash-*` Theme tokens, and installs a transient keymap that activates the matched control, supports Backspace prefix editing, and cancels cleanly on Escape.

**Returns.** Alist of `(CODE . REF)` pairs displayed, or nil.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-quick-jump nil runtime)`

**See also.** `etaf-quick-jump-input`, `etaf-quick-jump-cancel`, `etaf-key-quick-jump`.

#### Function: etaf-quick-jump-input (keys &optional runtime)

Feed hint letter string KEYS into RUNTIME's active quick-jump session.

**Arguments.** KEYS is a string of hint characters. RUNTIME defaults to the active or current-buffer Runtime.

**Returns.** `:activated`, `:prefix`, or `:cancelled`.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-quick-jump-input "a" runtime)`

**See also.** `etaf-quick-jump`, `etaf-quick-jump-cancel`.

#### Function: etaf-quick-jump-cancel (&optional runtime)

Cancel any active quick-jump overlay and transient map on mounted RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Returns.** Non-nil.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-quick-jump-cancel runtime)`

**See also.** `etaf-quick-jump`.

#### Function: etaf-caret-enter (&optional runtime pane position)

Enter read-only Emacs text cursor (`caret`) state on mounted RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime. Optional PANE locks cursor motion and selection to that column or scroll Ebox node; optional integer POSITION places point directly at that buffer position.

**Semantics.** Shows the user's native Emacs cursor, sets `ebox-allow-text-selection` to `t`, locks `ebox-cursor-locked-pane` to the target column pane, and activates column-confined Emacs cursor motion, `set-mark-command` (`C-SPC`), Shift-selection, `kill-ring-save` (`M-w`), `isearch` (`C-s`/`C-r`), and `Tab`/`S-Tab` column cycling while shadowing unbound single-letter application shortcuts. Clicking selectable non-control text invokes this transition automatically.

**Returns.** `t`.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-caret-enter runtime)`

**See also.** `etaf-caret-exit`, `etaf-caret-toggle`, `etaf-caret-active-p`.

#### Function: etaf-caret-exit (&optional runtime)

Exit read-only text cursor (`caret`) state on RUNTIME back to `navigation` state.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Deactivates any active mark, clears `ebox-cursor-locked-pane`, restores pre-caret `cursor-type` and `ebox-allow-text-selection` without changing scroll offsets, and returns keyboard ownership to `navigation` state. Invoked automatically when clicking a non-text canvas cell, clicking an interactive control, beginning an input session, or pressing `Escape`, `q`, `etaf-key-caret-toggle`, or `C-g` when no region is active (`C-g` with an active region deactivates the mark first while remaining in `caret` state).

**Returns.** `nil`.

**Errors.** `error→ etaf-runtime-error` when an explicit RUNTIME is not mounted.

**Example.** `(etaf-caret-exit runtime)`

**See also.** `etaf-caret-enter`, `etaf-caret-toggle`, `etaf-caret-active-p`.

#### Function: etaf-caret-toggle (&optional runtime)

Toggle read-only Emacs text cursor (`caret`) state on mounted RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Calls `etaf-caret-exit` when `caret` state is active, and `etaf-caret-enter` otherwise.

**Returns.** Non-nil when entering `caret` state, nil when exiting.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-caret-toggle runtime)`

**See also.** `etaf-caret-enter`, `etaf-caret-exit`, `etaf-caret-active-p`, `etaf-key-caret-toggle`.

#### Function: etaf-caret-active-p (&optional runtime)

Return non-nil while read-only text cursor (`caret`) state is active on mounted RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Returns.** Boolean.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-caret-active-p runtime)`

**See also.** `etaf-caret-enter`, `etaf-caret-exit`, `etaf-caret-toggle`.

#### Function: etaf-keys-effective-bindings (&optional runtime)

Return the compiled effective binding table for mounted RUNTIME.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Reads the single compiled key table that drives both live dispatch and `etaf-help-data`. Each element is a fresh plist containing `:key`, `:label`, `:source`, `:kind` (`application`, `region`, `extension` or `framework`), and optional `:events`, `:shadowed-by` and `:conflict-note`.

**Returns.** A list of binding plists.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

**Example.** `(etaf-keys-effective-bindings runtime)`

**See also.** `etaf-keys-check-conflict`, `etaf-help-data`.

#### Function: etaf-keys-check-conflict (key &optional runtime)

Check whether KEY conflicts with framework-reserved keys or RUNTIME's active bindings.

**Arguments.** KEY is a `kbd` string or key vector. RUNTIME is an optional mounted Runtime.

**Semantics.** Checks framework-reserved leading events first, then exact and prefix overlaps against RUNTIME's compiled active application bindings. Used by extensions and user tooling as the single conflict oracle.

**Returns.** Nil when conflict-free, or a plist `(:kind :key :owner :reason)`.

**Errors.** Signals when KEY is not a valid key description or vector.

**Example.** `(etaf-keys-check-conflict "M-f" runtime)`

**See also.** `etaf-keys-effective-bindings`, `etaf-keymap-reserved-events`.

#### Function: etaf-transient-begin (bindings &key keep-pred on-exit on-cancel prompt)

Install a transient keymap obeying ETAF keyboard invariants.

**Arguments.** BINDINGS is a sparse keymap or list of `(KEY COMMAND)` pairs. KEEP-PRED is an optional predicate passed to `set-transient-map`; ON-EXIT runs at most once when the transient state finishes; ON-CANCEL runs on Escape when BINDINGS does not bind `[escape]` itself; PROMPT displays a message when non-nil.

**Semantics.** Rejects any attempt to bind native `C-g`, guarantees Escape cancels cleanly, and returns a zero-argument exit function for explicit teardown.

**Returns.** A zero-argument exit function.

**Errors.** `error→ etaf-runtime-error` when BINDINGS is malformed or attempts to bind `C-g`.

**Example.** `(etaf-transient-begin '(("a" . my-action)) :prompt "Choose:")`

**See also.** `etaf-runtime-set-dismiss-handler`.

#### Function: etaf-runtime-set-dismiss-handler (runtime handler)

Set or clear a fallback Escape dismiss HANDLER on mounted RUNTIME.

**Arguments.** RUNTIME is a mounted Runtime. HANDLER is a zero-argument function or nil.

**Semantics.** Runs on Escape when no Host in the active scope chain supplies `:on-dismiss` (and outside an inner modal/local boundary). Used by floating panel hosts (`etaf-posframe-*`) so Escape stays inside ETAF's single keyboard slot instead of adding extra emulation maps.

**Returns.** HANDLER.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is unmounted or HANDLER is neither a function nor nil.

**Example.** `(etaf-runtime-set-dismiss-handler runtime #'close-panel)`

**See also.** `:on-dismiss`, `etaf-transient-begin`.

## Dismissing with Escape

<!-- index: Escape; dismissal -->

Escape is the framework key for closing the nearest thing that can be closed. The layer searches the scope chain from the focus outward for the nearest enabled Host with `:on-dismiss` and dispatches that callback; the key works without any binding on the Host, and a disabled inner control does not make the dialog behind it undismissable. `C-g` is deliberately not bound to this: it keeps Emacs's keyboard quit semantics. [Events](events.md#property-on-dismiss) defines the callback and the modal scope that contains the search.

## Help and the command palette

<!-- index: help; command palette; etaf-help; etaf-palette -->

Two surfaces expose the keyboard state. Help is for reading: it lists what the current scope can reach and never runs anything. The palette is for running: it offers the labelled commands and the focusable controls by name. Both are ordinary Lisp entry points, so applications can open them from their own menus as well as from the framework keys.

#### Function: etaf-help (&optional runtime)

Open read-only keyboard help as a modal inside mounted RUNTIME's existing buffer.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Calls inside an event or reactive batch wait for its pending work to publish. Capture the effective scope before the modal takes focus: labelled Host keys, effective application-local keymaps, framework navigation, region entries, scoped `:help` notes and readable control names. The existing buffer, Emacs window and application Runtime are reused; no help buffer or split is created. Repeated calls reuse the opening snapshot. Native editing ends with accepted input preserved, then the nearest enabled `:on-help-open` callback prepares the application before the snapshot is captured; a callback error or quit aborts opening. The core presentation scrolls; loading etaf-ui supplies the searchable `etaf-key-help` presentation. Descriptions never execute their commands. Escape leaves an active search edit first, then closes help; a pointer click on the backdrop also closes it without activating the background. While help is open, native window scrolling starts at the canvas top so the root-layer modal stays visible. Closing restores a surviving opener and the original window position; a rejected renderer also restores that position. Background application updates remain live without changing the captured scope.

**Returns.** The application buffer.

**Errors.** `error→ etaf-runtime-error` when the Runtime is not mounted.

**Example.** `(etaf-help runtime)`

**See also.** `etaf-help-close`, `etaf-help-data`, `etaf-help-view-function`, `etaf-palette`, `:keys`.

#### Function: etaf-help-close (&optional runtime)

Close in-buffer help and restore its surviving focus and window start.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Dispose only the help surface and its editing session. The retained application, its state and node scroll offsets survive. Inside an event or reactive batch, restore focus and the native window start after modal removal is published; this restoration never overrides a newer help opening or a Runtime unmounted in the same batch. A removed opener is not focused. C-g remains Emacs's native interrupt, not a close command. Unmounting also disposes help and its snapshot.

**Returns.** Non-nil when help was open; nil otherwise.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-help-data (&optional runtime)

Return a defensive, callback-free snapshot of the effective keyboard scope.

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** The plist contains string `:title` and `:scope`, plus `:groups`, `:notes` and `:controls`. A group has `:title`, `:source`, `:kind` (`application`, `framework` or `regions`) and `:entries`; each entry has `:key`, `:label`, `:source` and an optional key vector `:events`. Notes come from scoped Host `:help` strings; controls are readable names, never callbacks. Nearer Host keys shadow outer bindings even when unlabelled. Effective local maps supplement them, using a native menu-item label when available or the command's first documentation line otherwise; unrelated global minor modes are not application help. While help is open, return its opening snapshot. Mutable strings, vectors and lists are detached, so modifying the result cannot change the application or future snapshots.

**Returns.** The snapshot plist.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Variable: etaf-help-view-function

Select the help renderer without making core depend on the component catalog.

**Semantics.** Nil (the default) uses the core scrollable modal. Otherwise the value is a function of DATA and CLOSE returning a root-layer modal View. DATA follows `etaf-help-data`; CLOSE is a zero-argument dismissal callback. The View inherits the opening Host's Context and mounted lifetime. It must not create buffers or windows or execute listed business commands. Loading etaf-ui installs its renderer only when this value is nil, preserving an existing custom renderer. A renderer failure leaves the application usable and permits retrying.

**See also.** `etaf-help`, `etaf-key-help`.

#### Function: etaf-palette (&optional runtime)

Choose and run a command or control of mounted RUNTIME by name.

**Arguments.** RUNTIME defaults to the active Runtime.

**Semantics.** The candidates include all reachable `:keys` in the active scope (synthesizing fallback labels from standard slots, docstrings, symbol names, or key descriptions when omitted, and keeping entries unbound via `etaf-key-app-overrides` accessible), visible region jumps in scope, built-in `etaf-quick-jump` and `etaf-caret-toggle`, a `Close` entry when an `:on-dismiss` Host is in scope, focusable controls named by `:aria-label` or painted text, and `etaf-palette-providers` outside modal/local boundaries. Choosing a key runs its command; choosing a region focuses it; choosing a control focuses it and dispatches its press. Duplicate labels receive a numeric suffix. Reached via `M-x etaf-palette` or `P` from `etaf-help` (`etaf-ui-command-palette` in `etaf-ui` is a separate stateless modal catalog widget for application-defined command lists).

**Returns.** The result of the chosen command, or nil.

**Errors.** `error→ user-error` with the message `"No ETAF command is reachable here"` when the scope offers no candidate; `error→ etaf-runtime-error` when the Runtime is not mounted.

**Example.** `(etaf-palette runtime)`

**See also.** `etaf-help`, `:keys`, `:on-dismiss`.

## The Ebox buffer mode

<!-- index: ebox-buffer-mode; keymap; canvas input -->

A mounted buffer is application output, not editable text. `ebox-mount` therefore enables `ebox-buffer-mode`, a minor mode whose keymap turns the usual reading keys into navigation and keeps unbound printing keys from inserting themselves into the canvas.

#### Function: ebox-buffer-mode (&optional arg)

Minor mode for mounted Ebox buffers.

**Arguments.** ARG toggles the mode as for any minor mode; nil toggles, a positive argument enables, a negative argument disables.

**Semantics.** `ebox-mount` enables the mode and `ebox-unmount-buffer` disables it, so an application does not manage it directly. While it is on, the mode's map is laid over the buffer, overline margins are zeroed so a top border does not add to a row's ascent, and paren highlighting is turned off because painted text is not code. A native input session takes the keys it needs for editing. The mode is also what makes the canvas selection-free: an activated mark over the canvas is refused.

**Returns.** The mode variable after the toggle.

**Errors.** None.

**Example.** `(ebox-buffer-mode 1)`

**See also.** `ebox-buffer-mode-map`, `ebox-mount`.

#### Variable: ebox-buffer-mode-map

Keymap of mounted Ebox buffers: scrolling, focus navigation and activation.

**Semantics.** The map covers the whole reading and navigation surface: mouse wheel, fringe and margin scroll events and horizontal wheel swipes; `n`/`p`, `C-v`/`M-v`, SPC/S-SPC, `<next>`/`<prior>` and the `scroll-up-command`/`scroll-down-command` remaps; `q` to quit the window; Tab and S-Tab focus movement; RET and return activation; the arrow keys and `C-n`/`C-p`/`C-b`/`C-f` for `ebox-focus-direction`, which scroll when no focus stop lies that way; Home/End and `M-<`/`M->` for the group's or scope's first and last stop; and `mouse-movement` for hover content. Unbound printing keys are suppressed rather than left to self-insert, so a mounted canvas never becomes editable accidentally. Applications customize the map after Ebox is loaded to change shared bindings, and ETAF layers its Host keys and framework keys above it.

**Returns.** Not applicable; the variable holds the keymap.

**See also.** `ebox-buffer-mode`, `etaf-keymap-reserved-events`.

## Ebox keymaps

<!-- index: native keymap; activation binding; gesture binding -->

Ebox lets library authors create native keymaps with the same interaction shape ETAF lowers its Host callbacks into. A map can activate on the standard keys, bind additional sequences to zero-argument callbacks, or receive primary-button drag gestures with an optional lock modifier.

#### Function: ebox-keymap-create (&rest options)

Create a native keymap from OPTIONS.

**Arguments.** OPTIONS is a plist with these keys: `:activate`, a zero-argument callback bound to RET, return, SPC and — unless a drag gesture is also declared — the primary mouse button; `:bindings`, an alist of key descriptions or vectors paired with zero-argument callbacks; `:drag`, a one-argument callback receiving each gesture phase; `:drag-lock-modifier`, one of `shift`, `control`, `meta`, `super` or `hyper`, which keeps a drag alive across the button release; and `:drag-edge`, any non-nil value to report `edge` phases while a drag rests in or past a window edge band. The lock modifier requires `:drag`; a malformed option or callback fails when the map is created.

**Semantics.** The returned keymap is a normal Emacs keymap, suitable for the `:keymap` text property Ebox paints on a node. An activation binding claims the primary-button sequence so a press neither starts region selection nor reaches global commands and activates only when the release lands on the same owner; a drag binding claims the whole primary-button sequence and relays movement through the gesture callback, whose plist carries the phase, the event, the node, the window, the buffer, the start and current pixel positions, the delta, the pointer's overshoot past the text area and a cancellation reason. With `:drag-edge` the callback also receives `edge` phases carrying `:edges` and `:elapsed`; the engine reports intent and the application owns any scrolling, as [Dragging and Gestures](dragging-and-gestures.md#edge-intent-and-scrolling) describes. A map with both press-only and sequence bindings rejects a sequence that is a prefix of another, exactly as the application key layer rejects a key that both runs and starts a sequence. ETAF builds its Host keymaps with this primitive, which is why a `:on-press` Host behaves like an `:activate` binding and a `:on-drag` Host like a `:drag` binding.

**Returns.** The new keymap.

**Errors.** `error→ error` with the offending value for an unknown or repeated option, a lock modifier outside the supported set, a lock modifier without `:drag`, a non-function `:drag`, a `:bindings` value that is not an alist, a binding whose value is not a function, a key that is neither a string nor a vector, an empty key, a callback that does not accept zero arguments, or a binding overlapping an existing key.

**Example.** `(ebox-keymap-create :activate (lambda () (save)) :bindings '(("C-r" #'reload)))`

**See also.** [Events](events.md#property-on-drag), `:keys`, `ebox-mount`.

## The scoped key layer

<!-- index: emulation keymap; compiled keymap; scope chain -->

The layer operates as a single-slot four-state compiled keymap (`navigation`, `editing`, `passthrough`, `transient`) occupying one dedicated entry at the head of each Runtime buffer's local `emulation-mode-map-alists`, ahead of buffer-local maps without rewriting them. Applications declare keys on Host `:keys` so they appear in `?` help and the `:` palette, respect modal scopes and disabled Hosts, and preserve framework keys. In `navigation` state, the key layer compiles the active focus scope into a native Emacs keymap and single-source binding table cached by a lightweight signature, reserving `:filter` items only for pointer/wheel `:keys`, cross-pane point fallback outside boundaries, and lower canvas defaults. Because the scope chain stops at `:focus-scope` (`modal` or `local`) and the boundary parent map guards unbound printing keys, open dialogs are isolated by construction.

Sequence conflicts are structural rather than runtime: registering a sequence that extends another binding, or that another binding extends, is a render error, so the map never contains an ambiguous prefix. The scheme check for the Vim letters is the same idea applied to direction keys: a conflict is reported before the scheme changes.

## Key layer extension ports

<!-- index: key layer extension; base map hook; scope introspection; fallback binding -->

Shell and workspace subsystems attach workspace panes, command palettes, quick-jump hints, in-buffer help and close handlers onto ETAF's single-slot key layer through these hooks, variables and query helpers without calling internal functions.

#### Hook: etaf-keys-base-binding-functions

Abnormal hook run with `(MAP MODAL-P)` when `etaf-base-map` is rebuilt.

**Semantics.** Each function installs lowest-priority fallback bindings (typically with `etaf-keys-bind-fallback`) onto MAP; MODAL-P is non-nil when building the modal base map.

#### Variable: etaf-keys-pane-provider-function

Optional function `(RUNTIME)` returning pane scope information for RUNTIME, or nil.

**Semantics.** Returns a plist with `:panes` (visible panes in the active scope), `:all-panes` (all panes in RUNTIME) and `:active-pane` (current pane plist carrying `:id`, `:label`, `:ref` and optional `:keymap`). Installed by ETAF's workspace pane layer when loaded.

#### Hook: etaf-keys-pane-focus-hook

Abnormal hook run with `(RUNTIME REF)` when keyboard focus moves to Host REF.

**Semantics.** Allows pane managers to remember each pane's last focused control as focus moves across a mounted Runtime.

#### Variable: etaf-keys-pane-cycle-function

Optional function `(RUNTIME DELTA)` cycling workspace panes on Tab and S-Tab.

**Semantics.** DELTA is `1` (forward) or `-1` (backward). Returns non-nil when the pane cycle handled the step so core Tab focus traversal yields to it.

#### Hook: etaf-keys-modal-guard-functions

Abnormal hook run with `(RUNTIME BOUNDARY-P)` returning guard keymap(s) below the active scope's maps.

**Semantics.** Each function returns nil, a keymap or a list of keymaps inserted below the active scope's own keymaps during navigation keymap composition.

#### Hook: etaf-keys-dismiss-functions

Abnormal hook run with `(RUNTIME &optional QUERY-ONLY)` for dismissing extension layers on Escape.

**Semantics.** When QUERY-ONLY is non-nil, returns non-nil if an extension layer is currently dismissable; otherwise dismisses the layer and returns non-nil when handled.

#### Variable: etaf-keys-help-active-function

Optional function `(RUNTIME)` returning non-nil while an in-buffer keyboard help surface is open on RUNTIME.

#### Variable: etaf-keys-close-function

Optional zero-argument function invoked by fallback `q` when the active application does not bind `q`.

#### Hook: etaf-keys-reserved-event-functions

Abnormal hook of zero-argument functions returning extra reserved event vectors blocked from extension key layers.

#### Function: etaf-keys-rebuild-base-maps ()

Rebuild `etaf-base-map` (running `etaf-keys-base-binding-functions`) and refresh composed keymap stacks across all mounted Runtimes.

#### Function: etaf-keys-sync (runtime &optional force)

Synchronize mounted RUNTIME's composed keymap stack.

**Arguments.** RUNTIME defaults to the active or current-buffer mounted Runtime. When FORCE is non-nil, bypasses the scope cache signature and recompiles immediately.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-bind-fallback (map key command)

Bind KEY in MAP to COMMAND only when no lower buffer map claims KEY.

**Arguments.** MAP is a keymap; KEY is a `kbd` string or key vector; COMMAND is an interactive command or zero-argument function.

#### Function: etaf-keys-chain (runtime &optional from)

Return RUNTIME's active Host ref chain from FROM (or current focus/point) outward to the nearest scope boundary or root.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-boundary-p (runtime ref)

Return non-nil when Host REF is a `:focus-scope` (`local` or `modal`) boundary in RUNTIME.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-scope-root (runtime &optional from)

Return the Ebox root node of RUNTIME's active keyboard scope starting from FROM (or current focus/point).

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-scope-stops (runtime)

Return engine-ordered Ebox focus stop nodes inside RUNTIME's active keyboard scope.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-dismiss-ref (runtime chain)

Return the nearest enabled Host ref in CHAIN with `:on-dismiss` in RUNTIME, or nil.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-run (runtime ref command)

Execute COMMAND for Host REF in mounted RUNTIME inside an event batch.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-scope-info (runtime)

Return RUNTIME's active composed keymap scope info plist, synchronizing the stack first if needed.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-keys-keymap-metadata (map &optional sym)

Return recorded help metadata plist `(:name :group :entries)` for keymap MAP or keymap symbol SYM, or nil.

#### Function: etaf-keys-resolve-binding-key (runtime entry)

Resolve the effective key string or vector for key ENTRY in RUNTIME after applying `etaf-key-standard-actions` and `etaf-key-app-overrides`, or nil when unbound.

#### Function: etaf-keys-reserved-events ()

Return the list of event vectors reserved against extension key layers and input maps, combining core reserved events with `etaf-keys-reserved-event-functions`.

#### Function: etaf-runtime-key-layers (runtime)

Return the registered extension key layers alist on mounted RUNTIME.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

#### Function: etaf-runtime-active-keymap (runtime)

Return RUNTIME's currently composed active keymap, or nil.

**Errors.** `error→ etaf-runtime-error` when RUNTIME is not mounted.

## Errors and recovery

<!-- index: keyboard errors; key validation -->

Keyboard problems split by when they are detected. A malformed or conflicting `:keys` value, a binding of a reserved key, and a printing-key sequence all fail when the Host commits, with `error→ etaf-renderer-error` and a message naming the entry. A non-function `:on-direction` fails at commit; an invalid return value fails when the direction runs, with `error→ etaf-event-error`. `etaf-direction` rejects an unknown direction with `etaf-event-error`. `etaf-palette` with no reachable candidate is a `user-error`, and a key that resolves to nothing is not an error at all: it falls through to the buffer's maps, which is what lets a mounted canvas coexist with the user's editing commands.
