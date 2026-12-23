# etaf-anim Architecture

`etaf-anim` is a Ring 2 core package depending only on `etaf`.

## Design

- **Single shared clock**: one Emacs timer drives all active transitions, springs, frame sequences, tick subscriptions and timelines, emitting one reactive batch per tick and stopping automatically when idle.
- **Ref-based outputs**: `etaf-transition`, `etaf-spring`, `etaf-animation-frames`, `etaf-animation-tick` and `etaf-animation-timeline` return standard `etaf-ref` cells, so views observe them through normal `etaf-value` reads without a parallel rendering loop.
- **Scope ownership**: animations created inside an active `etaf-current-effect-scope` dispose automatically with their owning Component or Scope.
- **Visibility pausing**: when `etaf-animation-pause-hidden` is non-nil, animations capture the current Runtime buffer via `etaf-current-runtime` and freeze progress while no window displays that buffer.
