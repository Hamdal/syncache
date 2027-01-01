# Changelog

## 0.7.2

### Added

- Outbox records keep the invalidations of a write. The database upgrades to
  schema version 3 when it is opened; existing records are kept.

### Fixed

- An app and a background isolate can open the same file at the same moment,
  also when it is new or needs an upgrade. One of them could fail with "already
  exists", "duplicate column name", or "database is locked".
- Writes wait up to 30 seconds for another connection. In Android and Linux
  debug builds they could fail with "database is locked" almost immediately.
- Creating or upgrading the database completes as a whole or not at all.

### Changed

- `syncache` dependency constraint bumped to `^0.7.2`.
- Requires `drift` 2.34.0 or newer, which includes SQLite. Remove
  `sqlite3_flutter_libs` from your app if you have it.

## 0.7.1

### Fixed

- `SyncacheDriftDatabase.openFile` can be used by several isolates at once
  without failing with "database is locked". It now uses a write-ahead log, so
  SQLite keeps `-wal` and `-shm` files next to the database.
- Deleting very many entries by tag or pattern no longer fails with "too many
  SQL variables".
- Listing and matching keys no longer loads every cached value, which makes
  `cleanup` and pattern invalidation much faster on large caches.
- Patterns match keys that contain line breaks.

### Changed

- `syncache` dependency constraint bumped to `^0.7.1`.

## 0.7.0

### Added

- The `mutation_outbox` table gains three nullable columns — `entity_key`,
  `mutation_kind`, `operation_id` — persisted by `DriftMutationOutbox` so
  keyed coalescing and replay-safe operation ids survive process death.
  `SyncacheDriftDatabase` migrates schema v1 (0.6.0) to v2 in place with
  **idempotent** `ADD COLUMN`s (each column is added only when
  `PRAGMA table_info` says it is missing): existing rows keep replaying
  with all new fields null, and a migration interrupted by process death
  resumes where it stopped instead of failing on `duplicate column name`
  at every subsequent launch. A row whose `mutation_kind` value is
  unknown — or whose `entity_key`/`mutation_kind` pairing is broken (only
  one half present) — is treated as corrupted: skipped and reported via
  `onError` instead of wedging through recovery forever or silently
  dropping its coalescing axis.

### Changed

- `DriftMutationOutbox.loadAll` orders by the composite
  `(seq, queued_at, id)` — the core `MutationOutbox.loadAll` contract —
  instead of `seq` alone. No behavior change for records enqueued through
  `Syncache.mutate` (monotonic seqs).
- `syncache` dependency constraint bumped to `^0.7.0` — released in
  lockstep with the core package (shared `MutationOutbox`
  interfaces).

## 0.6.0

### Changed

- `syncache` dependency constraint bumped to `^0.6.0` — released in
  lockstep with the core package (shared `TaggableStore` /
  `MutationOutbox` interfaces). No API changes in this package.

## 0.5.0

- Initial release: Drift (SQLite) storage backend for Syncache.
- `DriftStore<T>`: `TaggableStore` + `IterableStore` over a `cache` table
  with a relational `cache_tags` index (full tag lifecycle contract:
  plain write preserves tags, `writeWithTags` replaces them, delete/clear
  remove mappings) and glob (`*`/`?`) pattern operations.
- `DriftMutationOutbox`: `MutationOutbox` over a `mutation_outbox` table
  (INSERT OR REPLACE / DELETE BY id / DELETE FROM / SELECT ORDER BY seq),
  with `optimisticSnapshot` persistence and corrupted-row tolerance.
- Store and outbox share **one** database connection: `clear` never touches
  outbox records, and cache + outbox writes can run in one SQL transaction.
