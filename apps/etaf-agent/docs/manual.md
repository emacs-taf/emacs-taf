# ETAF Agent Manual

`etaf-agent` runs natural-language operations across Emacs buffers, modes, and ETAF applications asynchronously in the background without interrupting active editing or reading. When `Superchat` is loaded on `load-path`, `etaf-agent` registers `'etaf` as a declarative Framework Pack (`etaf-agent-register-superchat-pack`) on the universal `Superchat` kernel so tasks persist on the SQLite `Tape`, support one-key atomic buffer undo, pause unattended high-risk operations without stealing focus, and open in `superchat-chat` for multi-turn follow-up.

## Workflow

1. Enable `(etaf-agent-mode 1)` and bind `etaf-agent-ask` to a global shortcut such as `C-c SPC`.
2. While reading or editing in any Emacs or ETAF buffer, press `C-c SPC`, type one instruction in the minibuffer, and press `RET`.
3. `etaf-agent` captures the `T=0` workspace snapshot before opening the minibuffer and returns focus immediately. You may switch buffers, scroll, close windows, or dispatch additional concurrent tasks right away.
4. Active tasks publish live stages through `etaf-activity-publish` (displayed in `etaf-island` and `mode-line`), evaluate public Elisp functions inside a window-preserving, timer-guarded, and prompt-blocking boundary, and surface progress, approval actions, and completion outcomes in non-focus-stealing bottom-right stacked floating cards (`etaf-posframe-show`) without writing to the minibuffer.
5. Run `M-x etaf-agent-open` (`C-c e A`) at any time to inspect the Read-Only Live UI monitor in `*ETAF Agent*`: press `v` to toggle Elisp code traces, `f` to continue a task in `superchat-chat`, `u` to atomically undo ordinary buffer mutations, or `y` / `a` / `n` to approve or deny a waiting high-risk call.

## User Options

- `etaf-agent-buffer-name`: Buffer name used by `etaf-agent-open` (`"*ETAF Agent*"` by default).
- `etaf-agent-endpoint`: OpenAI-compatible Chat Completions endpoint URL (`"https://api.deepseek.com/v1/chat/completions"` by default) for the standalone transport.
- `etaf-agent-model`: Model identifier sent to `etaf-agent-endpoint` (`"deepseek-chat"` by default).
- `etaf-agent-api-key`: API key string, zero-argument function returning a key, or `nil` to read `DEEPSEEK_API_KEY` and `OPENAI_API_KEY` from the environment.
- `etaf-agent-curl-program`: Path or executable name of `curl` (`"curl"` by default).
- `etaf-agent-max-concurrency`: Maximum number of background agent tasks running simultaneously (`3` by default).
- `etaf-agent-max-steps`: Maximum inspect/eval turns allowed per standalone task (`8` by default).
- `etaf-agent-request-timeout`: Timeout in seconds for each asynchronous model request (`60` by default).
- `etaf-agent-notify-ttl`: Duration in seconds for bottom-right task completion cards (`5.0` by default).
- `etaf-agent-async-eval-timeout`: Timeout in seconds for a single `eval_async` callback step (`15.0` by default).
- `etaf-agent-backend-function`: Optional custom asynchronous transport `(messages on-done on-error) -> cancel-fn` overriding external requests in tests.
- `etaf-agent-keys`: List of `(KEY COMMAND LABEL)` camera and control bindings active inside `*ETAF Agent*`.
- `etaf-agent-theme`: Per-application dual-theme configuration (`inherit` by default, following `etaf-theme-family` and `etaf-theme-appearance`).
