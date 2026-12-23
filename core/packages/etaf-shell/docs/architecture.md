# etaf-shell Architecture

`etaf-shell` is a Ring 3 core package layered over `etaf`, `ebox`, and `etaf-ui`.

## Extension Hook Integration

`etaf-shell` consumes only public `etaf` and `etaf-ui` APIs and attaches workspace shell features through the microkernel's extension ports:

- **Runtime extension table**: stores `active-pane`, `action-menu-state`, `quick-jump-state`, and `caret-state` via `etaf-runtime-ext-get` / `etaf-runtime-ext-put` / `etaf-runtime-ext-rem`.
- **Key-engine hooks**: registers fallback workspace bindings (`?`, `M-f`, `C-c v`, `:`, `.`) via `etaf-keys-base-binding-functions`, pane scope/cycling/memory via `etaf-keys-pane-provider-function`, `etaf-keys-pane-cycle-function`, and `etaf-keys-pane-focus-hook`, action-menu dismissal via `etaf-keys-dismiss-functions`, help masking via `etaf-keys-modal-guard-functions` and `etaf-keys-help-active-function`, and application closing via `etaf-keys-close-function`.
- **Unified overlay port**: `etaf-help` renders its searchable `etaf-key-help` modal through `etaf-runtime-set-overlay` (`etaf-surface`) and installs `etaf-help-view-function` plus `etaf-inspect-help-data-function`.
- **Lifecycle teardown**: registers cleanup handlers on `etaf-runtime-unmount-functions`.
