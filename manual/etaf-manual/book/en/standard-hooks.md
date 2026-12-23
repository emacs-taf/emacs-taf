# Standard Hooks

Hooks are the observation points the framework runs at defined moments. All are abnormal hooks: the value is a list of functions, and a buffer-local value, when set, replaces the global list for that buffer. Each row links to the entry that documents the arguments, timing and recovery.

<!-- index: hook; abnormal hook; observation point -->

| Hook | Runs when | Called with | Errors |
| --- | --- | --- | --- |
| [`ebox-unmount-functions`](ebox-mount-lifecycle.md#hook-ebox-unmount-functions) | A mount is being released by `ebox-unmount-buffer`, before the mount is detached and before the display settings are restored, so the buffer still answers `ebox-buffer-mount`. | the buffer | An error signals out of `ebox-unmount-buffer`, aborts the rest of the release and leaves the mount live. |
| [`ebox-focus-change-functions`](focus.md#hook-ebox-focus-change-functions) | `ebox-focus` moved the mount's focus; it does not run when the focused node is unchanged, and it runs inside the focus operation, so the mount already reports the new focus. | the previously focused node, or nil, and the newly focused node, or nil | An error propagates from the focus operation that ran the hook. |
| [`ebox-after-flush-functions`](incremental-updates-and-publication.md#hook-ebox-after-flush-functions) | A flush actually published, after the observer and the background sync; the buffer shows the new output and geometry is settled. | the buffer | An error in one function does not prevent the others from running. |
| [`ebox-viewport-prepare-functions`](viewport.md#hook-ebox-viewport-prepare-functions) | The viewport size updated in `ebox-refit`, before the relayout flushes so reactive layers can batch viewport-driven updates into the same flush. | the buffer | An error in one function does not stop the others. |
| [`ebox-viewport-change-functions`](viewport.md#hook-ebox-viewport-change-functions) | The viewport size changed, whether by a window resize or `ebox-mount-set-viewport`, once the relayout for the new size has settled. | the buffer | An error in one function does not stop the others. |
| [`ebox-display-change-functions`](viewport.md#hook-ebox-display-change-functions) | Buffer text scaling has settled and the retained tree has been remeasured, including fixed-size viewports. | the buffer | A callback error is reported by the viewport task; unstarted work remains queued after a quit. |
| [`ebox-display-window-change-functions`](viewport.md#hook-ebox-display-window-change-functions) | A window change settled and the mount was refit, when the window became the buffer's display window or its body pixel size changed; fixed viewports are notified too, borrowed lines are not. | the buffer and its display window | An error stops the rest of that frame's batch and is reported by the viewport task. |
| [`etaf-runtime-mount-functions`](runtime.md#hook-etaf-runtime-mount-functions) | `etaf-mount` finished its initial publication and registered the Runtime. | the Runtime | An error in one function is isolated and does not affect other observers or the mount. |
| [`etaf-runtime-after-commit-functions`](runtime.md#hook-etaf-runtime-after-commit-functions) | A mounted Runtime committed an application change (excluding initial mount and presentation-only flushes). | the Runtime | An error in one function is isolated. |
| [`etaf-runtime-after-flush-functions`](runtime.md#hook-etaf-runtime-after-flush-functions) | A non-presentation Ebox flush finished on the Runtime's buffer (including `:overflow scroll` scrolls, refits and application commits). | the Runtime | An error in one function is isolated. |
| [`etaf-runtime-unmount-functions`](runtime.md#hook-etaf-runtime-unmount-functions) | A mounted Runtime begins unmounting, before its segments and buffer bindings are released. | the Runtime | An error in one function is isolated. |
| [`etaf-runtime-meta-change-functions`](runtime.md#hook-etaf-runtime-meta-change-functions) | A mounted Runtime's resolved metadata snapshot changes through `etaf-runtime-set-meta` or a reactive metadata source. | the Runtime and its detached metadata plist | An error in one function is isolated. |
| [`etaf-runtime-focus-change-functions`](runtime.md#hook-etaf-runtime-focus-change-functions) | Logical Host focus changes inside a mounted Runtime. | the Runtime, previous Host ID (or nil) and next Host ID (or nil) | An error in one function is isolated. |
| [`etaf-activity-change-functions`](applications.md#hook-etaf-activity-change-functions) | A cross-application live activity is published, updated or removed. | EVENT (`publish` or `remove`), activity ID and detached activity plist (or nil) | An error in one function is isolated. |
| [`etaf-app-register-functions`](applications.md#hook-etaf-app-register-functions) | `etaf-app-register` registers or updates an application manifest. | application ID symbol and detached manifest plist | An error in one function is isolated. |
| [`etaf-notify-functions`](applications.md#hook-etaf-notify-functions) | `etaf-notify` records a new or grouped notification. | detached notification plist | An error in one function is isolated. |
| [`etaf-overlay-sync-functions`](applications.md#hook-etaf-overlay-sync-functions) | Fullscreen or floating PiP viewport geometry transitions settle. | no arguments | An error in one function is isolated. |
| [`etaf-key-navigation-enter-hook`](keyboard.md#hook-etaf-key-navigation-enter-hook) | Keyboard state transitions into `navigation` (such as leaving text input or raw passthrough). | the Runtime | An error in one function is isolated. |
| [`etaf-keys-base-binding-functions`](keyboard.md#hook-etaf-keys-base-binding-functions) | `etaf-base-map` is rebuilt. | the target keymap and `MODAL-P` | Propagates to the rebuild caller. |
| [`etaf-keys-pane-focus-hook`](keyboard.md#hook-etaf-keys-pane-focus-hook) | Keyboard focus moves to a committed Host reference. | the Runtime and the focused Host reference | An error in one function is isolated. |
| [`etaf-keys-modal-guard-functions`](keyboard.md#hook-etaf-keys-modal-guard-functions) | The navigation keymap stack composes guards below the active scope's maps. | the Runtime and `BOUNDARY-P` | An error in one function is isolated. |
| [`etaf-keys-dismiss-functions`](keyboard.md#hook-etaf-keys-dismiss-functions) | Escape checks or dismisses active extension layers. | the Runtime and optional `QUERY-ONLY` | An error in one function is isolated. |
| [`etaf-keys-reserved-event-functions`](keyboard.md#hook-etaf-keys-reserved-event-functions) | `etaf-keys-reserved-events` collects extra reserved event vectors. | no arguments | An error in one function is isolated. |
| [`etaf-inspect-value-preview-functions`](runtime.md#hook-etaf-inspect-value-preview-functions) | Runtime inspection formats a value preview string. | the value | First non-nil string wins; errors do not break inspection. |
| [`etaf-inspect-binding-format-functions`](runtime.md#hook-etaf-inspect-binding-format-functions) | `etaf-runtime-inspect-component` formats a named binding entry. | binding name and value | First non-nil plist wins; errors do not break inspection. |

## Notes

- `ebox-unmount-functions` is the explicit-release hook. Killing a buffer releases its mount through the buffer's kill hook and does not run it.
- The hooks run in the mount's buffer. Register a function that belongs to one application buffer with a buffer-local entry, `(add-hook 'HOOK FUNCTION nil t)`, and one that belongs to the process with the global list.
- `:on-focus-enter` is built on `ebox-focus-change-functions`: ETAF computes the Hosts between the previous and the new node and dispatches the callback on each, nearest first.
