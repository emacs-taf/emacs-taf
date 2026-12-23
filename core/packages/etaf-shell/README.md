# etaf-shell

Application lifecycle and manifest registry, named workspace panes, cross-application live activities and notifications, command palette, mnemonic action menu, quick-jump hints, caret selection mode, and searchable keyboard help for ETAF.

## Usage

```elisp
(require 'etaf)
(require 'etaf-ui)
(require 'etaf-shell)

(etaf-app-open "*hello*"
               (etaf-view (column (text "Hello ETAF Shell"))))
```

Customizable fallback keys (`etaf-key-help-open`, `etaf-key-quick-jump`, `etaf-key-caret-toggle`, `etaf-key-palette-open`) plug into `etaf-base-map` automatically when `etaf-shell` loads.

See [docs/architecture.md](docs/architecture.md) for extension hook wiring and `etaf-shell.el` for the full public API inventory.

## Verification

```sh
make -C core/packages/etaf-shell check
```
