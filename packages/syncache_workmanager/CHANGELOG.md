# Changelog

## 0.1.2

### Added

- `SyncacheBackgroundCacheRegistration(closeStorage:)` closes the store and
  outbox after a pass.

### Fixed

- A pass that cannot reach the server keeps its records for the next run; they
  used to be deleted once the retries were used up.
- A pass ends as soon as nothing more can be sent, instead of waiting for the
  time budget.
- The documentation opened plain Hive boxes in two isolates, which can lose
  writes. If you followed it, switch to `IsolatedHiveStore` and
  `IsolatedHiveMutationOutbox`, in the app as well as in the task.

### Changed

- `syncache` dependency constraint bumped to `^0.7.1`.

## 0.1.1

### Changed

- `syncache` dependency constraint widened to `^0.7.0`, and the SDK
  floors raised to their honest values (`sdk: ^3.5.0`,
  `flutter: ">=3.38.0"` — what the `workmanager` dependency has
  required all along). This package drives
  `processPendingMutations()` and constructs no `Mutation`s, so the core
  changes require no code changes here.

## 0.1.0

- Initial release.
- `SyncacheBackgroundFlusher`: flushes Syncache outbox mutations inside a
  workmanager background task — recovers pending records
  (`recoverPendingMutations`), sends them (`processPendingMutations`), and
  optionally sweeps expired entries (`cleanup`), within a wall-clock time
  budget suited to OS background-execution limits (≈30s on iOS, a few
  minutes on Android).
- `SyncacheBackgroundCacheRegistration`: wires one typed cache into the
  flusher via injected callbacks (`createCache`, `resolveRecord`) so the
  background isolate rebuilds fresh caches over the app's durable store
  and outbox.
- `SyncacheFlushReport`: per-task counts (recovered, remaining, swept),
  a budget-exhaustion flag, and duration.
- `runSyncacheTask` + `isSyncacheTask` + the canonical
  `syncacheFlushTaskName` / `syncacheCleanupTaskName` constants for wiring
  a workmanager `callbackDispatcher`, with `onReport` / `onError` hooks
  for background logging.
- `registerSyncachePeriodicFlush` / `registerSyncacheOneOffFlush`
  registration helpers defaulting to a network-connected constraint.
- Unsent mutations always stay in the outbox: a background pass that runs
  out of time or network never loses work.
