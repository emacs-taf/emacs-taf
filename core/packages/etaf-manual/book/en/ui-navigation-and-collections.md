# Navigation and Collections

The catalog's navigation components keep the user oriented inside an application: tabs switch between views, a breadcrumb shows the path back, steps show progress through a flow, and an accordion or tree discloses nested content. A list presents a selectable collection, and a pagination bar drives a Data Controller's pages. All of them compose ordinary buttons and flow layout, keep their state in caller-owned values or refs, and create no second focus or event system: the keyboard behavior is the catalog's baseline, and a selected item is shown by its paint, never by changing its padding, typeface or a prefix that would shift the row. [UI Overview](ui-overview.md) defines the controlled contract, [Buttons and Choice Controls](ui-buttons-and-choice-controls.md) the buttons and selection tint they compose, [Data Controllers](data-controllers.md) the controller the pagination follows, and [Keyboard](keyboard.md) focus groups.

## Items and state

<!-- index: navigation items; item key; selected state; caller-owned state -->

The navigation components share one item shape: a plist with a unique non-nil `:key`, a nonempty string `:label`, and optional extras — a scalar `:count` shown next to the label, a symbol `:ref` that lets a caller address that control directly, or, for the tree, nested `:children`. The list component uses the same idea with `:title` and an optional `:description`, and the tree's items may carry children of the same shape. Validation is strict about uniqueness: duplicate keys or labels are rejected, because a callback that receives only the key must be unambiguous.

State stays caller-owned. Tabs take an active key, the accordion an open key list, the tree an expanded key list, the pagination a controller, and each reports the next state through a callback rather than storing it. Selection and expansion are painted with the selection tint — the active tab, the open section, the current step — so the text itself never changes width when the state moves, and a row of tabs does not jump under the pointer. Each collector is one horizontal or vertical focus group, so the arrows move within it and Tab leaves it.

## Tabs, breadcrumb and steps

<!-- index: etaf-tabs; etaf-breadcrumb; etaf-steps -->

#### Component: etaf-tabs (&key items active on-change variant framed numbered)

Render controlled tabs from unique scalar keys and labels.

**Arguments.** ITEMS is the item list described above; an item may carry a scalar `:count` and a symbol `:ref`. ACTIVE is the selected key and must be present in ITEMS; it may be a value or a ref. ON-CHANGE receives the selected key and is required. VARIANT is the tab strip's class variant and defaults to `underline`.

**Semantics.** Each tab is a ghost button whose selected state uses the secondary Theme colors without changing its geometry or typeface; a count renders after the label in the muted color, so a tab can show how many items it holds. The strip is a horizontal focus group with the `tablist` role, and the selected tab carries `:aria-selected`. An item's `:ref`, when supplied, names its button so a caller can focus it directly.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is not an item list with unique keys and labels, ACTIVE is not a key in ITEMS, or ON-CHANGE is not a function.

**Example.**

```elisp
(etaf-tabs :active tab :on-change #'select-tab
           :items '((:key all :label "All" :count 12) (:key open :label "Open")))
```

**See also.** `etaf-steps`, `etaf-accordion`.

#### Component: etaf-breadcrumb (&key items on-select)

Render a navigation trail of strings; ON-SELECT receives a zero-based index.

**Arguments.** ITEMS is a nonempty list of strings. ON-SELECT is optional; when it is nil the trail is plain text.

**Semantics.** With a callback, each item is a ghost button and the last one carries `:aria-current`; the items are separated by a muted `/` label. The trail is a horizontal focus group, so the arrows move along the path instead of stepping through every crumb with Tab.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is empty or not a proper list of strings, or ON-SELECT is neither a function nor nil.

**Example.** `(etaf-breadcrumb :items '("Home" "Docs" "API") :on-select #'go-to)` 

#### Component: etaf-steps (&key items current on-change orientation start list-style)

Render ordered steps as a horizontal interactive stepper strip or a static vertical numbered/bulleted list.

**Arguments.** ITEMS is a required nonempty list of plists with unique scalar `:key`, unique nonempty string `:label`, and optional `:content` (a string or a zero-argument View function used by `vertical` steps). ORIENTATION is `horizontal` (default) or `vertical`. CURRENT is a key, ref or computed present in ITEMS; it is required when ORIENTATION is `horizontal` and ignored when `vertical`. ON-CHANGE is an optional function `(key)` (default nil) requesting a step in `horizontal` orientation and ignored when `vertical`. START is a non-negative integer (default 1) giving the starting index for `vertical` steps when LIST-STYLE is `decimal`. LIST-STYLE is `decimal` (default), `bullet` or `none`, selecting the leading marker for `vertical` steps.

**Semantics.** In `horizontal` orientation, each step is an interactive button reading `"N  LABEL"` with a muted `→` between steps; the current step uses the ghost Button's selected tint with unchanged padding and typeface, and the row wraps into a horizontal focus group with a row of gap between wrapped lines. In `vertical` orientation, steps render as a static vertical list with each item's marker, strong label and optional `:content` hanging from a vertical rail, ignoring CURRENT and ON-CHANGE.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is malformed, ORIENTATION is neither `horizontal` nor `vertical`, CURRENT is not a key in ITEMS in `horizontal` orientation, ON-CHANGE is neither a function nor nil, START is not a non-negative integer, or LIST-STYLE is outside `decimal`, `bullet` and `none`.

**Example.**

```elisp
(etaf-steps :current 'account :on-change #'goto-step
            :items '((:key account :label "Account") (:key billing :label "Billing")))
```

```elisp :figure A breadcrumb trail and a tabs strip
(etaf-view
 (column :width '(ch 44) :item-gap '(lh 1)
   (etaf-breadcrumb :items '("手册" "样式" "选择器"))
   (etaf-tabs :items '((:key overview :label "概览")
                       (:key details :label "细节"))
              :active 'overview
              :on-change #'ignore)))
```

## Disclosure and collections

<!-- index: etaf-accordion; etaf-tree; etaf-list -->

#### Component: etaf-accordion (&key items open on-toggle multiple numbered)

Render controlled disclosure sections. Items contain `:key`, `:label` and string or zero-argument function `:content`. OPEN is a list of expanded keys.

**Arguments.** OPEN is a list of keys present in ITEMS. ON-TOGGLE receives the next list of open keys and is required. MULTIPLE (default t) permits more than one open section.

**Semantics.** Each section is a ghost button with a downward disclosure icon when open and a rightward icon when closed, followed by its content. Its accessible name stays equal to the item label; `:aria-expanded` carries the expansion state. With MULTIPLE nil the next list contains at most one key; OPEN is validated against the item keys and the single-open rule, so a caller cannot leave the component in an inconsistent state.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is malformed, OPEN is not a list of item keys (or contains more than one key with MULTIPLE nil), a `:content` is neither a string nor a function, MULTIPLE is not a boolean, or ON-TOGGLE is not a function.

**Example.**

```elisp
(etaf-accordion :open open :on-toggle (lambda (next) (setq open next)) :multiple nil
                :items '((:key a :label "Details" :content "Body")))
```

#### Component: etaf-tree (&key items expanded on-toggle on-select lines numbered)

Render nested items with caller-owned expanded keys and selection callbacks.

**Arguments.** ITEMS is a nonempty list of tree items; each may carry `:children` of the same shape. EXPANDED is a list of open keys, as a value or a ref. ON-TOGGLE receives a key or the next expanded list; ON-SELECT receives a key. Either callback may be nil.

**Semantics.** The tree flattens the visible items into rows with two spaces of indentation per depth and a downward or rightward disclosure icon on branches. A branch row carries `:aria-expanded` and toggles on press; a leaf row selects on press. Right opens and Left closes the focused branch in place through the direction channel, so the keyboard can walk the hierarchy without activating a row. Expanded branches use the selection tint, and the tree is one vertical focus group.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is empty or malformed, EXPANDED is not a proper list, or a callback is neither a function nor nil.

**Example.**

```elisp
(etaf-tree :expanded expanded :on-toggle #'toggle-node :on-select #'open-file
           :items '((:key src :label "src"
                          :children ((:key main :label "main.el")))))
```

**See also.** `etaf-list`.

#### Component: etaf-list (&key items on-select checkbox selected)

Render a selectable list. ITEMS contain `:key`, `:title` and optional `:description`; selection is reported to ON-SELECT.

**Arguments.** Keys are unique and titles are nonempty strings; an empty list is allowed. ON-SELECT is optional; no selection state is created by the List.

**Semantics.** Each row is one stretched ghost button whose label is the title, with the description on the following line. The list is a vertical focus group, so arrows move between rows and every row keeps the full catalog button behavior — pointer, help text, activation and disabled support through the composed button.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is not a proper list of items with unique keys, nonempty string titles and optional string descriptions, or ON-SELECT is neither a function nor nil.

**Example.**

```elisp
(etaf-list :on-select #'open-item
           :items '((:key a :title "Alpha" :description "first")
                    (:key b :title "Beta")))
```

#### Component: etaf-virtual-list (&key items item-key render-item item-height estimate-height overscan height width selected-key on-select on-activate on-scroll scroll-anchor empty-view empty-label keys region focus-group ref class label)

Render a windowed virtual scrolling list whose mounted Host count stays proportional to the visible viewport instead of the total item count.

**Arguments.** ITEMS is a list, vector, or reactive source of items. ITEM-KEY is an optional single-argument function returning a unique scalar key for each item (defaulting to `:key`, `:id`, or the zero-based index). RENDER-ITEM is a required function `(ITEM INDEX SELECTED-P)` returning a View for each visible row. ITEM-HEIGHT enables the O(1) fixed line-height fast path; when nil, dynamic row heights start at ESTIMATE-HEIGHT (default `1`) and are measured post-commit via `etaf-host-ref-size`. OVERSCAN (default `4`) is the number of extra rows kept rendered above and below the viewport. HEIGHT is a positive line count or ECSS height (default `stretch`), WIDTH defaults to `stretch`, SELECTED-KEY is an optional value or reactive source, ON-SELECT and ON-ACTIVATE receive a key on keyboard navigation (`<up>`, `<down>`, `C-p`, `C-n`, `<prior>`, `<next>`, `<home>`, `<end>`, `RET`), ON-SCROLL receives the scroll offset in lines, SCROLL-ANCHOR (`top`, `bottom`, or nil) compensates scroll offsets when measured dynamic rows above the viewport change height, and EMPTY-VIEW or EMPTY-LABEL renders when ITEMS is empty. KEYS, REGION, FOCUS-GROUP, REF, CLASS, and LABEL configure the scrolling container.

**Semantics.** Only items inside the visible window plus OVERSCAN rows on each edge are materialized between top and bottom spacer boxes, keeping mount and scroll cost O(viewport) for thousands of rows. Scrolling within the overscan cushion stays inside Ebox without triggering a reactive re-render; crossing the cushion edge slides the window cleanly. Keyboard navigation moves selection through ON-SELECT and calls `etaf-scroll-to` only when the newly selected item leaves the visible viewport.

**Returns.** A View.

**Errors.** `error→ etaf-component-call-error` when ITEMS is not a list, vector or reactive source, RENDER-ITEM is not a function, ITEM-HEIGHT or ESTIMATE-HEIGHT is invalid, OVERSCAN is negative, SCROLL-ANCHOR is outside `top`/`bottom`/nil, or a callback is neither a function nor nil.

**Example.**

```elisp
(etaf-virtual-list
 :items rows
 :item-key (lambda (row) (plist-get row :id))
 :item-height 1
 :height 20
 :render-item (lambda (row _idx _sel)
                (etaf-view (text (expr (plist-get row :title))))))
```

**See also.** `etaf-list`, `etaf-text-grid`.

## Pagination

<!-- index: etaf-pagination; controller pager; page summary -->

#### Component: etaf-pagination (&key controller previous-ref next-ref previous-label next-label class color bgcolor border padding aria-label)

Render a controlled pager whose callbacks follow its committed CONTROLLER.

**Arguments.** CONTROLLER is a [Data Controller](data-controllers.md); when it is nil the pager shows its safe empty state (page 1 of 1 with no items). PREVIOUS-REF and NEXT-REF name the two buttons. PREVIOUS-LABEL and NEXT-LABEL override the complete Button captions. CLASS, COLOR, BGCOLOR, BORDER and PADDING override the surface, and ARIA-LABEL defaults to `"Pagination"`.

**Semantics.** The pager reads the controller's page, page size, total and status. It disables a button at the boundary and while a load is loading or refreshing; pressing one advances or retreats the controller through `etaf-data-previous-page` and `etaf-data-next-page`. The centre shows `"Page X / Y"` above `"A–B of T"`, the range of the items currently shown, painted with `:ui-pagination-muted-fg`. The bar is a wrapping row inside the `navigation` role, so it reflows in a narrow window instead of clipping.

**Returns.** A View.

**Errors.** The pager composes ordinary buttons; no prop is validated beyond the labels and references it forwards.

**Example.**

```elisp
(etaf-pagination :controller controller :previous-ref 'prev :next-ref 'next)
```

**See also.** `etaf-data-next-page`, `:ui-pagination-muted-fg`.

## Progressive keyboard cue components

<!-- index: etaf-key-cue; etaf-region-badge; etaf-number-gutter; etaf-action-strip; etaf-ui-cue-state; etaf-ui-region-border-color -->

The catalog provides four invariant-width cue components and two helper functions that render ETAF's progressive region-direct, viewport `1..9` reuse, and Layer 3 item-action states from Theme tokens without shifting layout.

#### Function: etaf-ui-cue-state (&optional runtime)

Return the current reactive dynamic key-cue snapshot for RUNTIME (or nil outside a mounted Runtime).

**Arguments.** RUNTIME defaults to the active or current-buffer Runtime.

**Semantics.** Reads `etaf-key-cues-ref` so calling Components subscribe reactively to region switches, scroll rebinding, Layer 3 open/close, and pulse expiration.

**Returns.** Snapshot plist or nil.

**See also.** `etaf-key-cues-ref`, `etaf-key-cues-snapshot`.

#### Function: etaf-ui-region-border-color (region-id &optional default-border)

Return the reactive border color for REGION-ID based on whether that region is active or flashing.

**Arguments.** REGION-ID is a declared region id symbol. DEFAULT-BORDER is the fallback color when REGION-ID is inactive (defaults to `:ui-panel-border`).

**Semantics.** Returns `:ui-region-flash-border` during a transition pulse, `:ui-region-active-border` while REGION-ID is active and calm, and DEFAULT-BORDER otherwise.

**Returns.** A color string or deferred theme token value.

**See also.** `etaf-panel`, `etaf-edge-panel`, `:ui-region-active-border`, `:ui-region-flash-border`.

#### Component: etaf-key-cue (&key shortcut tone width fallback visible-p)

Render a fixed-width keyboard shortcut cue badge whose footprint never changes across states.

**Arguments.** SHORTCUT is the shortcut string (or reactive source). TONE is `inactive` (default), `calm`, `active`, or `flash`. WIDTH is the fixed display width in columns. FALLBACK is the placeholder text shown when VISIBLE-P is nil (defaults to spaces of width WIDTH). VISIBLE-P controls whether SHORTCUT or FALLBACK is painted.

**Semantics.** Paints foreground, background, and subtle border strictly from the `:ui-cue-*` Theme tokens. Toggling visibility or tone never alters box width or height.

**Returns.** A View.

**See also.** `etaf-region-badge`, `etaf-number-gutter`, `:ui-cue-active-bg`.

#### Component: etaf-region-badge (&key region-id shortcut label)

Render a region direct-key badge tied reactively to REGION-ID.

**Arguments.** REGION-ID is the region `:id` symbol. SHORTCUT is the single-letter region key string. LABEL is optional descriptive text appended beside the badge.

**Semantics.** Watches `etaf-ui-cue-state` and shifts tone automatically between `inactive`, `active`, and `flash` as focus enters or leaves REGION-ID, honoring `etaf-key-cue-mode` while keeping constant width.

**Returns.** A View.

**See also.** `etaf-key-cue`, `etaf-panel`, `etaf-edge-panel`.

#### Component: etaf-number-gutter (&key ref fallback width)

Render a constant-width leading gutter cell showing the viewport-relative `1..9` digit assigned to REF.

**Arguments.** REF is the Host reference of a `:number-item` target. FALLBACK is the static text painted when REF has no active digit (defaults to spaces of width WIDTH). WIDTH defaults to 2 columns.

**Semantics.** Watches `etaf-ui-cue-state`: when REF is currently bound to a digit `1..9` in the active region, renders that digit with `calm`/`flash` cue styling; when REF owns Layer 3 actions, paints the active selection marker; otherwise paints FALLBACK in the exact same column width so rows never jitter horizontally.

**Returns.** A View.

**See also.** `:number-item`, `etaf-key-cue`, `etaf-action-strip`.

#### Component: etaf-action-strip (&key ref)

Render the inline Layer 3 item-action bar when REF is the active Layer 3 target (or when REF is nil and any target is active).

**Arguments.** REF is an optional Host reference restricting the strip to one item row, or nil to render a region-footer strip for whichever item inside the Runtime currently owns Layer 3.

**Semantics.** Displays numbered `1..9` action pills with `:ui-cue-active-*` / `:ui-cue-flash-*` badges and an `ESC 返回` hint. Clicking a pill or pressing its digit triggers the action and closes Layer 3; pressing Escape closes Layer 3 without leaving the enclosing view.

**Returns.** A View (empty when inactive).

**See also.** `:item-actions`, `etaf-item-actions-open`, `etaf-item-actions-close`.

#### Component: etaf-key-hint-bar (&key items show-regions show-numbers show-core)

Render a single-line reactive bottom keyboard hint bar derived from `etaf-ui-cue-state`.

**Arguments.** ITEMS is an optional list of `(KEY . LABEL)` cons cells or `(:key K :label L)` plists appended as secondary context hints. SHOW-REGIONS (default `t`) displays live region badges highlighting the active region; SHOW-NUMBERS (default `t`) reports active `1..9` quick-reach availability; SHOW-CORE (default `t`) appends compact core shortcuts (`M-f`, `C-c v`, `?`).

**Semantics.** Automatically adapts between Layer 3 action mode, modal scopes, and normal navigation with zero layout shift.

**Returns.** A View.

**See also.** `etaf-ui-cue-state`, `etaf-region-badge`, `etaf-action-strip`.

### Cue and region Theme tokens

#### Token: :ui-cue-inactive-bg

Background color of an inactive keyboard cue badge.

#### Token: :ui-cue-inactive-fg

Foreground color of an inactive keyboard cue badge.

#### Token: :ui-cue-inactive-border

Border color of an inactive keyboard cue badge.

#### Token: :ui-cue-calm-bg

Background color of a calm in-region cue (such as resting `1..9` digits in `contextual` mode).

#### Token: :ui-cue-calm-fg

Foreground color of a calm in-region cue.

#### Token: :ui-cue-calm-border

Border color of a calm in-region cue.

#### Token: :ui-cue-active-bg

Background color of an active region badge or Layer 3 action digit pill.

#### Token: :ui-cue-active-fg

Foreground color of an active region badge or Layer 3 action digit pill.

#### Token: :ui-cue-active-border

Border color of an active region badge or Layer 3 action digit pill.

#### Token: :ui-cue-flash-bg

High-contrast background color used during the transition highlight pulse (`etaf-key-cue-flash-duration`).

#### Token: :ui-cue-flash-fg

High-contrast foreground color used during the transition highlight pulse.

#### Token: :ui-cue-flash-border

Border color used during the transition highlight pulse.

#### Token: :ui-region-active-border

Panel border color while its bound `:region` is active and calm.

#### Token: :ui-region-flash-border

Panel border color during the transition pulse immediately after jumping into its bound `:region`.

## The pagination token

<!-- index: ui-pagination-muted-fg; page summary color -->

#### Token: :ui-pagination-muted-fg

The color of the pagination summary line.

**Semantics.** The `"A–B of T"` range uses this color while the page counter stays in the default foreground, so the exact range reads as supporting detail. The pager supplies a built-in fallback, so it paints without a provided Theme.

## Errors and recovery

- `error→ etaf-component-call-error` reports every rejected input through `etaf-check-prop`, naming the component, property, received value and expectation: duplicate keys or labels, an active or current key that is not in the items, an open list whose keys are not items, a bad section content, and non-function callbacks where one is required.
- Selection never mutates the caller's value: the callbacks receive the next key or key list and the application stores it, so a rejected or ignored change leaves the component showing its previous state.
- A tree's Right/Left return `release` when the focused row is not a branch or when the requested action would not change anything, so the direction key falls through to the surrounding layout instead of being consumed.
- A pager without a controller is not an error: it renders its empty state and keeps the buttons disabled.

**See also.** [UI Overview](ui-overview.md#errors-and-recovery), [Data Controllers](data-controllers.md).

```elisp :run
(etaf-view
 (column :item-gap '(lh 1)
   (etaf-tabs :active 'all :on-change #'ignore
              :items '((:key all :label "All" :count 12) (:key open :label "Open")))
   (etaf-list :on-select #'ignore
              :items '((:key a :title "Alpha" :description "first")
                       (:key b :title "Beta")))))
```
