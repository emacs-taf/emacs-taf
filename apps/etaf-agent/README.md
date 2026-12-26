# ETAF Agent

Asynchronous multi-task natural-language agent for the [ETAF](https://github.com/emacs-taf/etaf) ecosystem. Invoke `etaf-agent-ask` from any buffer, enter one sentence in the minibuffer, and immediately continue working in Emacs while multiple tasks execute concurrently in the background.

## Capabilities

- **Zero-blocking `T=0` context capture**: `etaf-agent-capture-context` snapshots the active buffer, selection, focused Host, and open ETAF sessions before entering the minibuffer, so switching buffers or closing windows right after pressing `RET` never misdirects running tasks.
- **Public Elisp functions as API**: background workers read registered package `;;; Commentary:` contracts directly via `etaf-agent-package-api` and evaluate plain public Elisp functions without custom adapter registries or framework coupling.
- **Bounded multi-task concurrency**: runs up to `etaf-agent-max-concurrency` tasks in parallel over non-blocking subprocesses while preserving the user's selected window, cursor position, and blocking unexpected minibuffer prompts.
- **Bottom-right floating notification cards & activity protocol**: publishes active tasks to `etaf-activity-*` (`mode-line` and `etaf-island`), and presents live task progress, high-risk approval controls, and completion results as non-focus-stealing bottom-right stacked floating cards (`etaf-posframe-show`) via `etaf-agent-mode` without polluting the minibuffer.
- **Pure Read-Only Live UI monitor**: `etaf-agent-open` mounts `*ETAF Agent*` with zero forms and zero mutation buttons, projecting live task streams, step latencies, and evaluated Elisp traces reactively.

## Installation

<!-- BEGIN:GENERATED:pkg-install-en:etaf-agent -->
> `etaf-agent` is currently incubating in the monorepo. Install from a source checkout of [`emacs-taf/emacs-taf`](https://github.com/emacs-taf/emacs-taf) (or [`emacs-taf/etaf`](https://github.com/emacs-taf/etaf) + this package):

```elisp
(dolist (pkg '("ecss" "ekp" "ebox" "etaf" "etaf-ui"))
  (add-to-list 'load-path (expand-file-name pkg "/path/to/etaf/packages")))
(add-to-list 'load-path "/path/to/etaf-agent")
(require 'etaf-agent)
```
<!-- END:GENERATED:pkg-install-en:etaf-agent -->

## Usage

```elisp
(require 'etaf-agent)
(etaf-agent-mode 1)
(global-set-key (kbd "C-c SPC") #'etaf-agent-ask)
```

Inside `*ETAF Agent*` (`M-x etaf-agent-open`), press `?` for keyboard help:

| Key | Command | Action |
| --- | --- | --- |
| `j` / `k` | `etaf-agent-next-task` / `etaf-agent-prev-task` | Move task selection |
| `1` | `etaf-agent-filter-all` | Show all tasks |
| `2` | `etaf-agent-filter-active` | Show running, queued, and waiting tasks |
| `3` | `etaf-agent-filter-done` | Show completed tasks |
| `4` | `etaf-agent-filter-error` | Show failed, waiting, or cancelled tasks |
| `v` | `etaf-agent-toggle-detail` | Expand or fold Elisp code traces |
| `f` | `etaf-agent-followup-task` | Continue selected task in `superchat-chat` |
| `u` | `etaf-agent-undo-task` | Atomically undo task's buffer mutations |
| `y` / `a` / `n` | `etaf-agent-approve-task` / `etaf-agent-always-allow-task` / `etaf-agent-deny-task` | Approve once, always allow, or deny waiting high-risk call |
| `x` | `etaf-agent-cancel-selected` | Cancel selected active task |
| `c` | `etaf-agent-clear` | Clear finished tasks |
| `L` | `etaf-agent-learn-task` | Distill verified task recipe into a skill |
| `q` | `etaf-agent-close` | Close monitor window |

Camera keybindings are customized through `etaf-agent-keys` (a list of `(KEY COMMAND LABEL)` triples):

```elisp
(with-eval-after-load 'etaf-agent
  ;; Rebind `j' to `n':
  (setq etaf-agent-keys
        (cons '("n" etaf-agent-next-task "Next task")
              (assoc-delete-all "j" (copy-sequence etaf-agent-keys)))))

;; Or clear all single-letter bindings:
;; (setq etaf-agent-keys nil)
```

See [docs/manual.md](docs/manual.md) for full configuration details.

## Checks

```sh
make check
```
