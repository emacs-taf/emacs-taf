;;; etaf-data.el --- Reactive data controllers, stores, subprocesses and caches for ETAF -*- lexical-binding: t; -*-

;; SPDX-License-Identifier: GPL-3.0-or-later

;; Author: ETAF contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (etaf "0.3.27"))
;; Keywords: ui, tools, convenience
;; URL: https://github.com/emacs-taf/etaf

;;; Commentary:

;; Reactive data sources and controllers, path-level reactive stores,
;; async loader lifecycles, run-to-completion subprocesses and list caches.
;;
;; Public API
;;
;; Load this package with (require 'etaf-data) after adding the repository
;; root to load-path.
;; Only the interfaces listed below are supported for use by other packages.
;; All unlisted symbols and implementation features are internal, including
;; names without a double hyphen.  Do not require files below lisp/ from consumers.
;; This Commentary is the authoritative export list; implementations and precise
;; docstrings remain beside their definitions.
;;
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
;;;###autoload (autoload 'etaf-async "etaf-data" nil nil)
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
;; Function: etaf-process-run (command &key callback timeout environment directory (output 'string) (coding 'utf-8-unix) name)
;;;###autoload (autoload 'etaf-process-run "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-process-cancel "etaf-data" nil nil)
;; Stop JOB from `etaf-process-run' without running its callback; return
;; non-nil when JOB had not settled yet.  Its process is deleted.
;;
;; Function: etaf-process-live-p (job)
;;;###autoload (autoload 'etaf-process-live-p "etaf-data" nil nil)
;; Return non-nil while JOB has neither settled nor been cancelled.
;;
;; Function: etaf-cli-service-package-root (feature marker-file &optional load-file)
;;;###autoload (autoload 'etaf-cli-service-package-root "etaf-data" nil nil)
;; Resolve the root directory of FEATURE containing MARKER-FILE, handling
;; native-compiled `.eln' files, LOAD-FILE, `locate-library', `package-alist',
;; and `buffer-file-name'.
;;
;; Function: etaf-cli-service-create (&key name program args-fn cwd env timeout-seconds decode-fn)
;;;###autoload (autoload 'etaf-cli-service-create "etaf-data" nil nil)
;; Create a reusable asynchronous JSON-CLI service handle with per-key
;; superseding cancellation, built-in timeouts, UTF-8 JSON decoding (or custom
;; DECODE-FN), stderr capture, and automatic `etaf-on-scope-dispose' binding when
;; called inside an active ETAF effect scope.
;;
;; Function: etaf-cli-service-p (x)
;;;###autoload (autoload 'etaf-cli-service-p "etaf-data" nil nil)
;; Return non-nil when X is an `etaf-cli-service' handle.
;;
;; Function: etaf-cli-service-call (service &key args key input timeout on-success on-error)
;;;###autoload (autoload 'etaf-cli-service-call "etaf-data" nil nil)
;; Run CLI SERVICE asynchronously with ARGS.  A non-nil KEY cancels any prior
;; in-flight invocation for that KEY before starting.  INPUT writes UTF-8 text
;; to stdin; TIMEOUT overrides SERVICE's default timeout; ON-SUCCESS receives
;; decoded stdout and ON-ERROR receives a structured failure plist.
;;
;; Function: etaf-cli-service-cancel (service &optional key)
;;;###autoload (autoload 'etaf-cli-service-cancel "etaf-data" nil nil)
;; Cancel in-flight request matching KEY (or call id) on SERVICE, or every
;; request when KEY is nil.  Return the number of cancelled requests.
;;
;; Function: etaf-cli-service-cancel-all (service)
;;;###autoload (autoload 'etaf-cli-service-cancel-all "etaf-data" nil nil)
;; Cancel every in-flight request on SERVICE and return the cancelled count.
;;
;; Function: etaf-cli-service-dispose (service)
;;;###autoload (autoload 'etaf-cli-service-dispose "etaf-data" nil nil)
;; Dispose SERVICE, cancelling all in-flight processes and timers cleanly.
;; Safe to call repeatedly and from `etaf-on-scope-dispose'.
;;
;; Function: etaf-cli-service-call-sync (service &key args input timeout)
;;;###autoload (autoload 'etaf-cli-service-call-sync "etaf-data" nil nil)
;; Run CLI SERVICE synchronously with ARGS and optional INPUT and TIMEOUT.
;; Return `(:ok t :value DECODED :exit 0 :stderr TEXT)' or an error plist.
;;
;; Function: etaf-data-cancel (controller)
;;;###autoload (autoload 'etaf-data-cancel "etaf-data" nil nil)
;; Cancel CONTROLLER's pending request without stopping it; return CONTROLLER.
;; Loaded items remain available.  A cancelled write has unknown external
;; certainty unless its provider already reported a committed result; cancelling
;; its subsequent refresh never changes that known result.
;;
;; Function: etaf-data-controller (source &key query (page 1) (page-size 20) selection auto-load name item-key owner-scope initial-result timeout)
;;;###autoload (autoload 'etaf-data-controller "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-error "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-item-identity "etaf-data" nil nil)
;; Return ITEM's stable selection identity in CONTROLLER.
;;
;; The identity comes from the Controller's explicit `:item-key', then from its
;; source capability, and otherwise is ITEM itself.
;;
;; Function: etaf-data-items (controller)
;;;###autoload (autoload 'etaf-data-items "etaf-data" nil nil)
;; Return CONTROLLER's loaded items ref.
;;
;; Function: etaf-data-load (controller)
;;;###autoload (autoload 'etaf-data-load "etaf-data" nil nil)
;; Start CONTROLLER's source load; return the synchronous result or nil pending.
;; Loading before first success uses `loading'; later reads use `refreshing' and
;; retain items.  Completion publishes `success', `error' or `cancelled'.
;; Synchronous source errors are recorded and re-signaled.  Asynchronous source
;; errors are recorded; rendering errors still signal from completion.
;; A new load cancels the old request.  Superseding a pending write records unknown
;; external certainty; it does not imply rollback.
;;
;; Function: etaf-data-memory-source (items &key id-key name)
;;;###autoload (autoload 'etaf-data-memory-source "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-mutate "etaf-data" nil nil)
;; Run source OPERATION with PAYLOAD and then reconcile its result.
;; Synchronous writes return their result.  An asynchronous write returns nil
;; while pending; inspect status and mutation outcome after completion.  A second
;; write is rejected while the first write is pending.  Cancellation, timeout or
;; an unclassified external failure never implies that the write was rolled back.
;;
;; Function: etaf-data-mutate-many (controller operations)
;;;###autoload (autoload 'etaf-data-mutate-many "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-mutation-outcome "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-next-page "etaf-data" nil nil)
;; Move CONTROLLER to the next page and return the new page.
;;
;; Function: etaf-data-page (controller)
;;;###autoload (autoload 'etaf-data-page "etaf-data" nil nil)
;; Return CONTROLLER's page ref.
;;
;; Function: etaf-data-page-size (controller)
;;;###autoload (autoload 'etaf-data-page-size "etaf-data" nil nil)
;; Return CONTROLLER's page-size ref.
;;
;; Function: etaf-data-previous-page (controller)
;;;###autoload (autoload 'etaf-data-previous-page "etaf-data" nil nil)
;; Move CONTROLLER to the previous page and return the new page.
;;
;; Function: etaf-data-query (controller)
;;;###autoload (autoload 'etaf-data-query "etaf-data" nil nil)
;; Return CONTROLLER's query ref.
;;
;; Function: etaf-data-reconciliation-state (controller)
;;;###autoload (autoload 'etaf-data-reconciliation-state "etaf-data" nil nil)
;; Return CONTROLLER's current reconciliation state symbol, if any.
;; A committed mutation starts `reconciliation-pending'; its refresh ends in
;; `reconciled' or `reconciliation-error'.  Other outcomes report
;; `rolled-back' or `external-unknown'.  No mutation yet returns nil.
;;
;; Function: etaf-data-retry-reconciliation (controller)
;;;###autoload (autoload 'etaf-data-retry-reconciliation "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-reload "etaf-data" nil nil)
;; Reload CONTROLLER; return the synchronous result or nil while pending.
;;
;; Function: etaf-data-select (controller identity &optional (selected-p t))
;;;###autoload (autoload 'etaf-data-select "etaf-data" nil nil)
;; Select or deselect IDENTITY in CONTROLLER.
;;
;; When SELECTED-P is nil, remove IDENTITY from the selection.
;;
;; Function: etaf-data-select-one (controller identity)
;;;###autoload (autoload 'etaf-data-select-one "etaf-data" nil nil)
;; Replace CONTROLLER selection with the single IDENTITY.
;;
;; Use this explicit single-selection operation for tables and list views.  The
;; existing `etaf-data-select' API remains additive for multi-select controls.
;;
;; Function: etaf-data-selected-item (controller &optional item-key)
;;;###autoload (autoload 'etaf-data-selected-item "etaf-data" nil nil)
;; Return the loaded item matching CONTROLLER's first selected identity.
;;
;; ITEM-KEY overrides the function supplied to `etaf-data-controller'.  When no
;; key function is available, item identity is compared directly.  Return nil
;; when the selection or current page has no matching item.
;;
;; Function: etaf-data-selected-ref (controller identity)
;;;###autoload (autoload 'etaf-data-selected-ref "etaf-data" nil nil)
;; Return CONTROLLER's stable boolean selection ref for IDENTITY.
;;
;; The returned ref changes only when IDENTITY enters or leaves the controller's
;; selection.  Repeated calls for the same identity return the same ref for the
;; controller lifetime.  Updates made through the selection APIs or by writing
;; the public `etaf-data-selection' ref directly are both reflected.
;;
;; Function: etaf-data-selection (controller)
;;;###autoload (autoload 'etaf-data-selection "etaf-data" nil nil)
;; Return CONTROLLER's selected identity list ref.
;;
;; Function: etaf-data-set-page (controller page)
;;;###autoload (autoload 'etaf-data-set-page "etaf-data" nil nil)
;; Set CONTROLLER page to PAGE and return PAGE.
;;
;; Function: etaf-data-set-page-size (controller page-size)
;;;###autoload (autoload 'etaf-data-set-page-size "etaf-data" nil nil)
;; Set CONTROLLER page size to PAGE-SIZE and return PAGE-SIZE.
;;
;; Function: etaf-data-set-query (controller query)
;;;###autoload (autoload 'etaf-data-set-query "etaf-data" nil nil)
;; Set CONTROLLER query to QUERY and return QUERY.
;;
;; Function: etaf-data-source (&rest capabilities)
;;;###autoload (autoload 'etaf-data-source "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-source-capabilities "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-data-source-load-page "etaf-data" nil nil)
;; Load and normalize one SOURCE page without creating a Controller.
;; QUERY is passed through unchanged.  PAGE and PAGE-SIZE default to 1 and 20.
;; This public preparation boundary performs no reactive publication; callers may
;; use its result as `:initial-result' for `etaf-data-controller'.
;; Only synchronous sources are supported; an asynchronous descriptor signals
;; `etaf-async-error' without starting its work.
;;
;; Function: etaf-data-status (controller)
;;;###autoload (autoload 'etaf-data-status "etaf-data" nil nil)
;; Return CONTROLLER's status ref.
;;
;; The status is idle, loading, refreshing, success, error or cancelled.
;; Read-only reloads use refreshing after an accepted result; writes use loading.
;; Previous items remain readable until a successful load replaces them.
;;
;; Function: etaf-data-stop (controller)
;;;###autoload (autoload 'etaf-data-stop "etaf-data" nil nil)
;; Stop CONTROLLER, dispose its Scope, and return cleanup errors.
;;
;; Error: etaf-data-stopped-error
;; ETAF data controller has been stopped
;; Catch this condition with condition-case; failed calls do not return a value.
;;
;; Function: etaf-data-total (controller)
;;;###autoload (autoload 'etaf-data-total "etaf-data" nil nil)
;; Return CONTROLLER's total matching item count ref.
;;
;; Function: etaf-list-cache-create (&key interval grace max-backoff stop-codes)
;;;###autoload (autoload 'etaf-list-cache-create "etaf-data" nil nil)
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
;;;###autoload (autoload 'etaf-list-cache-put "etaf-data" nil nil)
;; Cache ROWS and TOTAL under KEY and return the stored entry.
;; The entry records its arrival time, which is what the staleness rule and the
;; background refresh order read; the backend reply stays the source of truth.
;; VERSION, when the backend offers a version token, is stored so a caller can
;; send it with the next request. AT optionally supplies a persisted observation
;; time (nonnegative seconds since epoch); future times are clamped to now.
;; Omitting AT records the current time. Invalid AT leaves the cache unchanged.
;;
;; Function: etaf-list-cache-version (cache key)
;;;###autoload (autoload 'etaf-list-cache-version "etaf-data" nil nil)
;; Return KEY's stored version token, or nil.
;;
;; Function: etaf-list-cache-touch (cache key &optional version)
;;;###autoload (autoload 'etaf-list-cache-touch "etaf-data" nil nil)
;; Mark KEY's entry as just checked without replacing its rows.
;; A backend that answers that nothing changed for a conditional request
;; reports it here, so the entry is fresh again and no repaint happens.
;;
;; Function: etaf-list-cache-note-success (cache)
;;;###autoload (autoload 'etaf-list-cache-note-success "etaf-data" nil nil)
;; Record that a load succeeded: clear the failure backoff and any pause.
;;
;; Function: etaf-list-cache-note-failure (cache &optional code)
;;;###autoload (autoload 'etaf-list-cache-note-failure "etaf-data" nil nil)
;; Record that a load failed with error CODE and throttle the retries.
;; An unknown CODE backs the next attempt off; a stop-code (auth, blocked)
;; pauses background refreshes until a load succeeds.
;;
;; Function: etaf-list-cache-blocked-p (cache)
;;;###autoload (autoload 'etaf-list-cache-blocked-p "etaf-data" nil nil)
;; Return non-nil when CACHE paused background refreshes until a load succeeds.
;;
;; Function: etaf-list-cache-retry-at (cache)
;;;###autoload (autoload 'etaf-list-cache-retry-at "etaf-data" nil nil)
;; Return the time before which CACHE starts no background refresh, or nil.
;;
;; Function: etaf-list-cache-entry (cache key)
;;;###autoload (autoload 'etaf-list-cache-entry "etaf-data" nil nil)
;; Return KEY's cached entry (:rows :total :at), or nil.
;;
;; Function: etaf-list-cache-rows (cache key)
;;;###autoload (autoload 'etaf-list-cache-rows "etaf-data" nil nil)
;; Return KEY's cached rows, or nil.
;;
;; Function: etaf-list-cache-total (cache key)
;;;###autoload (autoload 'etaf-list-cache-total "etaf-data" nil nil)
;; Return KEY's cached total, or 0.
;;
;; Function: etaf-list-cache-stale-p (cache key &optional now interval)
;;;###autoload (autoload 'etaf-list-cache-stale-p "etaf-data" nil nil)
;; Return non-nil when KEY's entry is older than INTERVAL seconds.
;; NOW defaults to the current time and INTERVAL to the cache's own interval;
;; a key without an entry is missing rather than stale.
;;
;; Function: etaf-list-cache-unchanged-p (cache key rows total)
;;;###autoload (autoload 'etaf-list-cache-unchanged-p "etaf-data" nil nil)
;; Return non-nil when ROWS and TOTAL equal what KEY already holds.
;; A caller uses this to leave the page untouched when a background reply did
;; not change anything.
;;
;; Function: etaf-list-cache-next (cache keys &optional now interval)
;;;###autoload (autoload 'etaf-list-cache-next "etaf-data" nil nil)
;; Return the KEY that a background refresh should load next, or nil.
;; KEYS is the caller's ordered list of candidates; the stalest stale entry
;; comes first, and when every entry is fresh the first KEY without an entry is
;; warmed.  Nil while the cache is busy, inside its grace period, or when every
;; KEY is fresh and cached, so one refresh runs at a time.
;;
;; Function: etaf-list-cache-start (cache)
;;;###autoload (autoload 'etaf-list-cache-start "etaf-data" nil nil)
;; Start CACHE: begin its grace period and allow background refreshes.
;; A caller that already runs its own timer starts the cache once and then asks
;; `etaf-list-cache-next' what to load.
;;
;; Function: etaf-list-cache-arm (cache function &key interval)
;;;###autoload (autoload 'etaf-list-cache-arm "etaf-data" nil nil)
;; Arm CACHE to call FUNCTION every INTERVAL seconds until disarmed.
;; Uses INTERVAL, or the cache's own interval.  Arming again replaces the
;; previous timer and restarts the grace period; FUNCTION takes no arguments
;; and usually loads the key `etaf-list-cache-next' returns.
;;
;; Function: etaf-list-cache-armed-p (cache)
;;;###autoload (autoload 'etaf-list-cache-armed-p "etaf-data" nil nil)
;; Return non-nil when CACHE has a background refresh timer armed.
;;
;; Function: etaf-list-cache-busy-p (cache)
;;;###autoload (autoload 'etaf-list-cache-busy-p "etaf-data" nil nil)
;; Return non-nil when CACHE has a background refresh in flight.
;;
;; Function: etaf-list-cache-set-busy (cache busy)
;;;###autoload (autoload 'etaf-list-cache-set-busy "etaf-data" nil nil)
;; Record that CACHE has, or has not, a background refresh in flight.
;;
;; Function: etaf-list-cache-disarm (cache)
;;;###autoload (autoload 'etaf-list-cache-disarm "etaf-data" nil nil)
;; Stop CACHE's background refresh and clear its busy marker.
;; Call it when the owning session is disposed; a disarmed cache reports no
;; background work even after its entries grow old.
;;
;; Error: etaf-store-error
;; Invalid ETAF Store operation; parent is `etaf-reactive-error'.
;;
;; Function: etaf-store-create (initial-state &key name)
;;;###autoload (autoload 'etaf-store-create "etaf-data" nil nil)
;; Create a path-level fine-grained reactive store from keyword plist INITIAL-STATE.
;; NAME optionally labels diagnostics.  Updating one nested path notifies only
;; observers of that path, its ancestors, and its descendants.
;;
;; Function: etaf-store-p (x)
;;;###autoload (autoload 'etaf-store-p "etaf-data" nil nil)
;; Return non-nil when X is an `etaf-store'.
;;
;; Function: etaf-store-get (store &rest path)
;;;###autoload (autoload 'etaf-store-get "etaf-data" nil nil)
;; Read value at keyword PATH in STORE and subscribe only to that path.
;; PATH may be keyword arguments (`:user :name') or a keyword list (`(:user :name)').
;;
;; Function: etaf-store-set (store path value)
;;;###autoload (autoload 'etaf-store-set "etaf-data" nil nil)
;; Set keyword PATH in STORE to VALUE, notifying only affected path subscribers.
;; Unchanged values under `equal' perform no notifications.  Return VALUE.
;;
;; Function: etaf-store-update (store path function &rest arguments)
;;;###autoload (autoload 'etaf-store-update "etaf-data" nil nil)
;; Replace PATH in STORE with FUNCTION applied to its current value and ARGUMENTS.
;;
;; Function: etaf-store-patch (store &rest pairs)
;;;###autoload (autoload 'etaf-store-patch "etaf-data" nil nil)
;; Apply alternating PATH VALUE PAIRS to STORE inside one reactive batch.
;;
;; Function: etaf-store-select (store path &optional projector)
;;;###autoload (autoload 'etaf-store-select "etaf-data" nil nil)
;; Return a scoped `etaf-computed' reading PATH in STORE (optionally mapped
;; through PROJECTOR) comparing results with `equal'.
;;
;; Function: etaf-store-snapshot (store)
;;;###autoload (autoload 'etaf-store-snapshot "etaf-data" nil nil)
;; Return an untracked deep copy of STORE's current root plist.
;;
;; Function: etaf-store-reset (store &optional new-state)
;;;###autoload (autoload 'etaf-store-reset "etaf-data" nil nil)
;; Reset STORE to NEW-STATE (or its initial state) inside one reactive batch,
;; notifying only paths whose values actually changed.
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
                               (locate-library "etaf-data")
                               buffer-file-name))
             (when (stringp file)
               (let* ((dir (file-name-directory file))
                      (sub (and dir (expand-file-name "lisp" dir))))
                 (when (and sub
                            (file-directory-p sub)
                            (or (file-exists-p (expand-file-name "etaf-data.el" dir))
                                (file-exists-p (expand-file-name "etaf-data.elc" dir))))
                   (throw 'found sub))))))))
    (when lisp-dir
      (add-to-list 'load-path lisp-dir))))

(require 'etaf)
(require 'etaf-async)
(require 'etaf-data-source)
(require 'etaf-data-controller)
(require 'etaf-store)
(require 'etaf-process)
(require 'etaf-cli-service)
(require 'etaf-list-cache)

(provide 'etaf-data)
;;; etaf-data.el ends here
