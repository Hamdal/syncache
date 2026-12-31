# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- `PendingMutationRecord.invalidates` and `invalidateTags`. Custom
  `MutationOutbox` implementations should store them; records without them
  keep working.

### Fixed

- A durable write that is replayed after a restart performs its `invalidates:`
  and `invalidateTags:`. They used to be lost with the process.

## 0.7.1

This release is about not losing, duplicating, or resurrecting data. Two
defaults change on purpose; see *Changed*.

### Changed

- **Durable writes survive running out of retries.** With an outbox, a
  mutation whose retries were used up is no longer deleted. Its handle still
  settles with `MutationFailure`, but it stays queued (status `failed`) and is
  attempted again on every later flush and after a restart. Later writes to
  the same key or entity wait behind it; others pass. If your `send` throws
  for permanent errors, return `MutationVerdict.rejected` or use `retryIf`, or
  restore the old behavior with
  `MutationRetryConfig(keepWhenExhausted: false)`.
- `mutate()` with an outbox returns once the write is saved, not after the
  server has answered. Await `handle.outcome` for the server's answer.
- `clearScope` throws `UnsupportedError` for a store that can neither match
  nor enumerate keys, instead of silently clearing nothing. It now also works
  with a plain `IterableStore`.
- Default retry delays are capped: 30 seconds for fetches, 5 minutes for
  mutations.
- `QueryKey` percent-encodes `%`, `&`, and `=` inside parameter names and
  values. Only keys containing those characters change; such entries are
  fetched again once.

### Added

- `Syncache(encodeOptimisticSnapshot:)` saves the exact optimistic value with
  every durable write, so there is no snapshot to pass per call.
- `MutationRetryConfig.keepWhenExhausted`.
- `Syncache.isFlushingMutations`.
- `mutateList` and `mutateListItem` accept `payload` and `optimisticSnapshot`,
  so list edits can be replayed after a restart.

### Fixed

- Mutations: a cache write that fails after the server accepted a mutation no
  longer sends it again.
- Mutations: ids are unique across restarts. They used to start over with each
  process and could overwrite writes that were still waiting in the outbox.
- Mutations: writes made before `recoverPendingMutations` no longer replay
  ahead of older ones.
- Mutations: records with a snapshot are recovered even when their cache entry
  is gone, and `cleanup` keeps expired entries that queued writes still need.
- Mutations: `clearScopeMutations` also deletes records that were never
  recovered, and a recovery that is running at that moment no longer brings
  them back.
- Mutations: calling `recoverPendingMutations` more than once no longer sends
  writes twice.
- Mutations: an edit made while an earlier one for the same key is being
  confirmed builds on the confirmed value.
- Mutations: the outbox record is deleted as soon as the server confirms;
  refetching invalidated watchers no longer holds up the queue.
- Mutations: a `retryIf` or `delay` callback that throws no longer stops the
  queue, and removing a mutation that waits for a retry no longer blocks the
  ones behind it.
- Mutations: a superseding write also performs the invalidations of the write
  it replaced.
- Fetches: a response that is older than a local edit or an invalidation no
  longer overwrites the cache or brings back a cleared scope, and pending
  edits stay visible when fresh data arrives.
- Fetches: a `304 Not Modified` no longer confirms a value that was changed
  locally.
- Fetches: cancelling one caller no longer cancels others waiting for the same
  request, and a cancellation is counted once.
- Scopes: `*` and `?` in a scope name match literally when invalidating or
  clearing the scope.
- `PaginatedCache`: `loadMore` after `refresh` no longer duplicates rows, a
  refresh of a full window keeps the fresh first page, and
  `clearScope(refetchWatchers: false)` no longer triggers a fetch.

## 0.7.0

### Changed

- **BREAKING**: `Mutation.send` now receives a `MutationSendContext<T>` (the
  optimistic `value`, the stable `operationId`, and a per-process `attempt`
  counter) and returns a `Future<MutationVerdict<T>>` instead of a bare
  value. `MutationVerdict` is a sealed set: `Applied` (the write landed —
  wrap the previously-returned value in `MutationVerdict.applied(...)`),
  `Retry` (transient per the server; re-attempted after an optional
  server-advised delay without consuming the retry budget and without
  firing `onMutationRetry`), and `Rejected` (deterministic 4xx-class
  rejection; see below). Throwing from `send` keeps the exact previous
  semantics (retryIf/maxAttempts, plus the conflict machinery for
  `SyncacheConflictException`), so migration is mechanical and incremental:
  `send: (user) => api.update(user)` becomes
  `send: (ctx) async => MutationVerdict.applied(await api.update(ctx.value))`.
- **BREAKING**: `MutationOutcome` gained the `MutationRejected` and
  `MutationSuperseded` cases, so exhaustive `switch`es over outcomes must
  add them (sealed-class exhaustiveness makes this a compile-time break,
  same as 0.6.0's `MutationResolved`).
- Mutations that throw with `retryIf` returning `false` still settle on the
  first attempt, but rejection-classified sends can now settle as
  `MutationRejected` — a distinct, honest outcome — instead of surfacing as
  budget exhaustion.

### Added

- **Keyed coalescing.** `mutate(entityKey:, mutationKind:)` opts a mutation
  into per-entity coalescing: when a mutation is enqueued for an entity
  that already has a pending (not in-flight) mutation, the newer intent
  **replaces** the older one instead of queueing behind it — closing the
  silent-data-loss class where FIFO replay over a version-preconditioned
  backend loses the newest offline edit. Precedence: `upsert` replaces
  `upsert`; `delete` (tombstone) replaces `upsert` or `delete`; an `upsert`
  never replaces a pending `delete` (delete-then-re-create replays in
  order, never silently resurrecting). The survivor settles the replaced
  mutation's handle with the new `MutationSuperseded` outcome + new
  `SyncacheObserver.onMutationSuperseded(key, supersededById)` event,
  inherits its outbox position (`seq`), and performs no store write (the
  cache already reflects the newest intent). In-flight sends are exempt
  (they cannot be retracted; the existing same-cache-key rebasing chains
  values); a `retrying` mutation is replaceable — coalescing cancels a
  doomed retry. Works with or without an outbox; entity keys are backend
  identity and are never scope-prefixed by `ScopedSyncache`. Fits
  PUT/DELETE-shaped (upsert/tombstone) endpoints — POST-create flows must
  not pass `entityKey`. The pair is validated: passing only one of
  `entityKey`/`mutationKind` throws `StateError`.
- **Per-scope mutation reset.** New `Syncache.clearScopeMutations(scope)`
  discards every pending mutation whose cache key lives in `scope`
  (keys prefixed `'$scope:'`) and deletes their outbox records — closing
  the cross-account replay class where a signed-out account's queued
  writes could land in the next session. The returned future resolves
  **after** the outbox deletes land, so a following
  `recoverPendingMutations` cannot race them and resurrect the old
  account's records. In-flight sends cannot be retracted, but they are
  not exempt from the guarantee: each is marked discard-on-settle (a
  success settles normally; a failure, `Retry` verdict, or conflict is
  dropped, never retried) and its durable record is deleted during the
  clear, so a crash mid-request cannot replay the signed-out account's
  write either. `ScopedSyncache.clearPendingMutations()` is now the scoped
  delegate (returns `Future<int>`); the all-scopes behavior moved to
  `ScopedSyncache.clearAllPendingMutations()` (**BREAKING**). See the
  account-switch recipe in the `clearScopeMutations` dartdoc and the
  README's scoping section.
- **Composite outbox ordering.** `MutationOutbox.loadAll` is now specified
  as `(seq, queuedAt, id)` ascending (implementations must honor it;
  `MemoryMutationOutbox` does). The tie-break makes the keyed-coalescing
  crash window deterministic: the survivor's record is saved before the
  superseded one is deleted, so a crash in between leaves two records with
  the same `seq`, and replaying older-first converges on the survivor for
  unconditioned backends. (Preconditioned backends see the stale replay
  bump the version and the survivor fail loudly — see the README.)
- **Mutation verdicts.** `send` returns a sealed `MutationVerdict<T>`:
  `Applied(value)` settles with `MutationSuccess`, `Rejected(reason)`
  settles terminally with the new `MutationRejected<T>` outcome + new
  `SyncacheObserver.onMutationRejected(key, reason)` event (the optimistic
  value stays visible; no store write, invalidation, or refetch is
  performed by the rejection), and `Retry(after?)` paces a re-attempt
  without consuming `MutationRetryConfig.maxAttempts` (backoff keyed on the
  attempt counter, so repeated `Retry()` verdicts grow rather than spin;
  `onMutationRetry` intentionally does not fire — it is an error event).
- **Default `operationId`.** Every new `PendingMutationRecord` carries a
  UUID-shaped, persisted idempotency key (`Random.secure()`, no new
  dependency) — stable across retries **and** crash-replay — surfaced to
  `send` via `MutationSendContext.operationId`. Records persisted before
  this release decode with a null `operationId` (by design; do not
  synthesize a fallback), and that null is preserved through recovery —
  `MutationSendContext.operationId` stays null for them, so apps
  forwarding the key only when non-null never send a synthetic id.
  `mutate(operationId: ...)` accepts an app-supplied key. See the README
  "Replay safety" checklist.

### Fixed

- **Superseded mutation's outbox record could outlive its deletion when
  the survivor's save failed.** The crash-safe ordering deleted the
  superseded record unconditionally after `_saveToOutbox` completed, but
  that method reports save failures via `onOutboxError` instead of
  throwing — so a failed survivor save still deleted the victim's
  durable record, and a crash then lost **both** writes. The victim's
  delete is now gated on the survivor's record actually landing (or the
  survivor itself being discarded): on a failed save the older intent
  survives and replays, as before the introduction of coalescing.
- **`clearPendingMutations` could not stop a retrying mutation.** The
  keep-the-in-flight-send rule keyed on queue position, so a mutation
  sleeping out a `Retry`-verdict (or budget) backoff — not in flight —
  was kept and kept sending after the clear. `clear()` now keeps only
  genuinely syncing mutations and marks them discard-on-settle: their
  current attempt may land, but a failed attempt settles
  `MutationDiscarded` instead of re-entering the retry loop, honoring the
  documented "no further mutations are processed" contract.
- **Legacy records' null `operationId` was silently replaced on
  recovery.** The recovery path handed the record's (deliberately null)
  id into a constructor that mints a fresh one — every crash-replay of a
  pre-0.7.0 record sent a different UUID to the server, breaking
  server-side dedupe for apps that forward the key only when non-null.
  Recovery now preserves null verbatim
  (`PendingMutation.recovered`).

## 0.6.0

### Added

- **Pagination / infinite lists.** `PaginatedCache<T>` (core) fetches pages
  one at a time and accumulates them into a windowed list stored as a
  normal cached value — so persistence, `mutateList`/`ListOperation`
  optimistic edits, outbox durability, and pattern/tag invalidation all
  work on paginated data. Includes: `loadMore` (coalesced, failure-safe,
  cursor-preserving), `refresh` (re-fetch page 1 and merge, deduping the
  tail by `==`), `invalidate` (re-fetch page 1, drop the tail), `maxItems`
  front-trimming, automatic refetch on external invalidation
  (`autoRefreshOnInvalidation`, default on; eviction/clear never refetch),
  and a post-restart rule that refresh-merges instead of duplicating the
  rehydrated window. Flutter: `PaginatedCacheBuilder<T>` — a thin builder
  exposing state plus a `loadMore` callback; scroll wiring stays app-owned.
- **Dynamic observer registration.** `Syncache.addObserver(observer)` /
  `removeObserver(observer)` attach and detach observers after
  construction (the constructor list stays immutable). Additive.
- **Conflict resolution.** Throw `SyncacheConflictException<T>(serverValue)`
  from a mutation's `send` when the server rejects a stale write (typically
  HTTP 409 with the server's current state in the body). Syncache never
  retries a conflict: it consults a `ConflictResolver<T>` — passed per call
  via `mutate(conflictResolver: ...)`, or configured cache-wide via
  `Syncache(conflictResolver: ...)` — stores the resolved value (re-applying
  mutations queued behind it), removes the outbox record, and settles the
  handle with a new `MutationResolved<T>(resolvedValue, wasConflict)` outcome.
  Built-in resolvers: `serverWins<T>()` and `clientWins<T>()`. New observer
  events: `onMutationConflict(key, error)` and `onMutationResolved(key)`.

### Changed

- **BREAKING**: `MutationOutcome` gained the `MutationResolved` case, so
  exhaustive `switch`es over outcomes must add it (sealed-class exhaustiveness
  makes this a compile-time break for code that switches without a default).
- Conflicts thrown without any configured `ConflictResolver` now fail the
  mutation terminally instead of being retried (only affects code already
  throwing `SyncacheConflictException`, which did not exist before this
  release).

## 0.5.0

### Added

- **Typed entries API.** `cache.entry(key, fetch: ..., policy: ..., ttl: ...,
  tags: ...)` returns a `SyncacheEntry<T>` — a lightweight, stateless view of
  one cache key bound to its fetcher and default parameters. Entries expose
  `get` / `getWithMeta` (with per-call policy override), `watch` /
  `watchWithMeta`, `refresh` (get with `Policy.refresh`), `set`, and
  `invalidate`, each delegating to the identical `Syncache` operation.
  Entries hold no stream controllers or other resources: they are cheap to
  create, shareable, and never need disposing. `ScopedSyncache.entry(...)`
  creates entries with automatic scope prefixing (`entry.key` is the
  resolved, prefixed key).

## 0.4.0

### Added

- **Bounded caches with LRU eviction.** `MemoryStore` now implements the new
  optional `BoundedStore` capability: pass `maxLength` (constructor or the
  settable property) to evict the **least-recently-used** entry whenever a
  write exceeds the limit — reads and writes both refresh recency, evicted
  entries leave the tag maps, and every eviction fires `onEvict`. Default
  stays unbounded. `Syncache` wires a bounded store's evictions into its
  observers, so apps see `SyncacheObserver.onEvict(key)` (watchers are not
  refetched — eviction is a capacity event, not an invalidation).
- **`IterableStore` capability** (`keys()`): implemented by `MemoryStore`,
  `SharedMemoryStore`, and `HiveStore`. `Store` itself is unchanged — both
  new capabilities are opt-in interfaces so third-party backends keep
  compiling.
- **`Syncache.cleanup()`**: removes every expired entry in one pass and
  returns the count; swept keys notify observers (`onInvalidate`) and their
  watchers refetch exactly like `invalidate()` does (streams stay open).
  Returns 0 for
  stores without key enumeration.
- **Automatic cleanup options** (both default `null` = manual only):
  `cleanupInterval` runs a periodic sweep (timer cancelled in `dispose`),
  and `opportunisticCleanupEvery` sweeps at most once per N writes —
  constant amortized cost, disable with `null`.
- **`SyncacheStats` snapshots** via the async `Syncache.stats` getter:
  hits, misses, fetches started/succeeded/failed/retried/cancelled, stores,
  invalidations, evictions, live pending-mutation count, and approximate
  `entryCount` (null when the store can't enumerate). Counters only — no
  per-key maps. `resetStats()` zeroes everything; pass a
  `Set<SyncacheCounter>` to reset individual counters. Powered by an
  internal observer that never appears in the `observers` list.
- **`SyncacheObserver.onEvict(key)`** for bounded-store evictions.
- **`LoggingObserver.verbose`** (default `true`): set `false` to suppress
  the high-frequency `CACHE HIT` / `FETCH START` / `STORE` lines.

### Changed

- `LoggingObserver` documentation now points Flutter apps at
  `syncacheDebugLog` (from `syncache_flutter`) to route output through
  `debugPrint`; pure Dart keeps `print`.

## 0.3.0

### Added

- **Durable mutation outbox (opt-in).** Pass a `MutationOutbox` to the
  `Syncache` constructor and every enqueued mutation is mirrored to it as a
  `PendingMutationRecord` (id, key, monotonic `seq`, caller-supplied JSON
  `payload`, `queuedAt`). Records are deleted when the mutation settles and
  are **preserved across `dispose()`**, so a freshly constructed cache can
  replay unsynced writes after a process restart.
- `Syncache.recoverPendingMutations(resolve)`: replays persisted records in
  enqueue order without re-writing the optimistic update, reports records
  that fail to resolve via `SyncacheObserver.onOutboxReplayFailed` (never
  dropped silently), and flushes immediately when online. Returns the number
  of mutations re-enqueued.
- `Syncache.mutate(payload: ...)`: persists a JSON-safe payload with the
  record. Throws `StateError` when a payload is given but no outbox is
  configured — fail loud instead of silently losing durability.
- **Exact replay via optimistic snapshots.** `Syncache.mutate` accepts
  `optimisticSnapshot:` — a JSON-safe snapshot of the optimistic value —
  persisted with the record, and `Syncache` accepts
  `decodeOptimisticSnapshot:` to decode it at recovery. Replay then sends
  the *exact pre-death value* instead of re-deriving
  `apply(currentCached)`, which double-applied base-dependent mutations
  (increments, appends) when the cache retained the optimistic state.
  Records stored without a snapshot fall back to re-derivation (documented
  below); a record that carries a snapshot but no configured codec fails
  loudly via `onOutboxReplayFailed` instead of silently falling back.
- `SyncacheObserver.onOutboxError(Object error)`: outbox write failures never
  block cache operations.
- `MemoryMutationOutbox`: in-process reference implementation of the outbox
  contract (survives dispose/recreate, not process death).
- `PendingMutationInfo.payload` so a UI can describe queued changes.
- `ScopedSyncache.mutate(payload: ...)` and
  `ScopedSyncache.recoverPendingMutations`.

### Implementation notes

- When an outbox is configured, `mutate()` resolves only after the record is
  persisted (a crash after `mutate()` completes can never lose the write).
  Memory-only behavior (no outbox) is unchanged from 0.2.0.
- **Replay values come from optimistic snapshots.** Pass
  `optimisticSnapshot:` to `mutate()` (and configure
  `decodeOptimisticSnapshot:` on the cache) and replay sends the exact
  pre-death value. Records stored without a snapshot fall back to
  re-deriving `apply(currentCached)` — computed only, never re-written to
  the store — which can double-apply base-dependent mutations when the
  cache retained the optimistic write. If a replayed record's cache entry
  is gone, the record is reported via `onOutboxReplayFailed`.
- Replayed records keep their original ids; the internal id/seq counters are
  seeded past them so new mutations can never collide with or order before
  replayed ones.

## 0.2.0

### BREAKING CHANGES

- **Invalidation no longer closes watch streams.** `invalidate`,
  `invalidateTag`, `invalidateTags`, `invalidatePattern`, and `clear` used to
  close the affected watchers' streams (a `CacheBuilder` landed in
  `ConnectionState.done` and never recovered). Invalidation now refetches each
  affected watcher with the fetch/policy/ttl it was created with: fresh data is
  emitted on success, the error is emitted as a stream error on failure (the
  stream stays open), and `Policy.cacheOnly` watchers receive a
  `CacheMissException` without closing. Listeners keep the last value until the
  refetch completes (stale-while-invalidated). `ConnectionState.done` now only
  occurs when every listener unsubscribes or the cache is disposed. Code that
  relied on a stream's `onDone` firing after invalidation must be updated.
- **`mutate()` returns `Future<MutationHandle<T>>`** (previously
  `Future<void>`). Plain `await cache.mutate(...)` call sites keep compiling;
  only code that explicitly typed the result is affected. The handle resolves
  with a sealed `MutationOutcome`: `MutationSuccess(serverValue)`,
  `MutationFailure(error, stackTrace, retried)`, or `MutationDiscarded`.
- **`clear()` gains an optional `refetchWatchers` parameter** (default `true`,
  so existing calls keep refetching — which is the new behavior instead of
  closing streams). Pass `clear(refetchWatchers: false)` for silent bulk wipes.
  The flag is also available on `clearScope` and `ScopedSyncache.clear`.
- **`ReactiveNetwork` added to core.** A `Network` that also exposes
  `onConnectivityChanged`. Custom `Network` classes are unaffected; see below.

### Added

- **Automatic mutation flush on reconnect.** When the provided `network` is a
  `ReactiveNetwork`, `Syncache` subscribes to its connectivity changes and
  processes pending mutations as soon as the device is back online — no new
  `mutate()` call required. Queued mutations are no longer only processed when
  the next mutation is enqueued.
- `Syncache.processPendingMutations()` — force a queue pass manually
  (idempotent while a pass is running or the network is offline).
- `Syncache.removePendingMutation(String id)` — remove a specific queued
  mutation by its `PendingMutationInfo.id`; the mutation's handle settles with
  `MutationDiscarded`. `removeFirstPendingMutation()` is deprecated in favor of
  this.
- `MutationHandle` / sealed `MutationOutcome` (`MutationSuccess`,
  `MutationFailure`, `MutationDiscarded`) — await a specific mutation's server
  confirmation, retry exhaustion, or removal.
- Seeded queue streams: `pendingMutationsStream` and `isSyncedStream` now emit
  their current state to every new listener before live updates, so late
  subscribers (e.g. a sync indicator built after mutations were queued) see the
  present state immediately.
- `Syncache.clearScope` / `ScopedSyncache.clear` accept `refetchWatchers`.

### Fixed

- Removing an in-flight mutation (via queue control) no longer makes the
  processing loop drop the *next* queued mutation on completion — mutations are
  now removed by identity instead of by position.

## 0.1.2

### Fixed

- `mutateListItem` with `updateWhere` now sends the item matching the predicate (previously it sent the first item of the list and never evaluated the predicate)
- `mutateListItem` with `removeWhere` now calls `send` once per removed item, deduplicated by `idSelector` (previously the server call was silently skipped)
- Plain `write` now preserves existing tags on all `TaggableStore` implementations — behavior was previously inconsistent between `MemoryStore`/`SharedMemoryStore` (preserve) and `HiveStore` (clear). The contract is now documented on `TaggableStore`: plain `write` preserves tags, `writeWithTags` replaces them
- `CacheMissForConditionalException` is now exported from the public API and extends `CacheMissException`, so conditional cache misses can be caught with a single `on CacheMissException` clause
- `ScopedSyncache.prefetch` now passes through `PrefetchRequest.retry`
- Documentation: fixed the `Network`, `RetryConfig`, and `SyncacheObserver` examples; policy table now includes `cacheAndRefresh`

### Added

- `ScopedSyncache.set` and `ScopedSyncache.watchWithDependencies`
- `ScopedSyncache.prefetchOne` accepts a `retry` parameter
- Shared `TaggableStore` conformance suite covering tag lifecycle semantics
- Tests for `getConditional` (conditional headers, 304 handling, cache-miss behavior)

## 0.1.1

- Add `Policy.cacheAndRefresh` - returns cached data immediately and always refreshes in background (unlike `staleWhileRefresh` which only refreshes when expired)

## 0.1.0

- Initial release
- Core caching with five policies: offlineFirst, cacheOnly, networkOnly, refresh, staleWhileRefresh
- Reactive streams via `watch()` and `watchWithMeta()`
- Optimistic mutations with automatic background sync
- Tag-based cache invalidation
- Pattern-based cache invalidation (glob support)
- Request deduplication for concurrent fetches
- Retry with exponential backoff
- Cancellation token support
- Scoped caches with key prefixing
- Parallel and dependency-graph prefetching
- Observer pattern for logging and analytics
- MemoryStore and SharedMemoryStore implementations
