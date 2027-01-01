import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';

part 'drift_database.g.dart';

/// The `cache` table: one row per cached entry.
///
/// The entry value is stored as JSON text and deserialized by the
/// [DriftStore](package:syncache_drift/syncache_drift.dart) codecs, mirroring
/// the serialization shape of `HiveStore`. Timestamps are stored as
/// epoch-milliseconds integers so the schema stays engine-agnostic.
@DataClassName('CacheEntry')
class CacheEntries extends Table {
  /// The cache key (primary key).
  TextColumn get key => text()();

  /// The JSON-encoded cached value.
  TextColumn get value => text()();

  /// Version of this entry, used for conflict detection.
  IntColumn get version => integer()();

  /// When the entry was stored (epoch milliseconds).
  IntColumn get storedAt => integer()();

  /// Time-to-live in milliseconds, or `null` for entries that never expire
  /// based on time.
  IntColumn get ttlMs => integer().nullable()();

  /// HTTP ETag for conditional requests, if any.
  TextColumn get etag => text().nullable()();

  /// HTTP last-modified timestamp (epoch milliseconds), if any.
  IntColumn get lastModified => integer().nullable()();

  @override
  String get tableName => 'cache';

  @override
  Set<Column> get primaryKey => {key};
}

/// The `cache_tags` table: a relational tag index for [CacheEntries].
///
/// Tags live in their own table (one row per `(key, tag)` pair) instead of
/// being embedded in the entry, so tag lookups are real indexed SQL queries
/// — no scans of the value table. An index on [tag] backs
/// `getKeysByTag`/`deleteByTag`.
@DataClassName('CacheTag')
@TableIndex(name: 'cache_tags_tag_idx', columns: {#tag})
class CacheTags extends Table {
  /// The cache key this tag is associated with.
  TextColumn get key => text()();

  /// The tag.
  TextColumn get tag => text()();

  @override
  String get tableName => 'cache_tags';

  @override
  Set<Column> get primaryKey => {key, tag};
}

/// The `mutation_outbox` table: durable pending-mutation records.
///
/// This table lives in the **same database** as [CacheEntries] and
/// [CacheTags]. Clearing the cache never touches it, and — because both
/// share one connection — outbox writes can run inside the same SQL
/// transaction as cache writes.
@DataClassName('MutationOutboxRecord')
@TableIndex(name: 'mutation_outbox_seq_idx', columns: {#seq})
class MutationOutboxEntries extends Table {
  /// Stable mutation id (primary key).
  TextColumn get id => text()();

  /// The cache key this mutation affects.
  TextColumn get key => text()();

  /// Monotonic enqueue order; `loadAll` returns rows ordered by this column.
  IntColumn get seq => integer()();

  /// The caller-supplied JSON payload of the mutation.
  TextColumn get payload => text()();

  /// When the mutation was enqueued (epoch milliseconds).
  IntColumn get queuedAt => integer()();

  /// JSON-encoded optimistic snapshot, or `null` when the caller opted out.
  ///
  /// Persisting this lets recovery replay the *exact* pre-death optimistic
  /// value, matching the behavior of the Hive outbox.
  TextColumn get optimisticSnapshot => text().nullable()();

  /// The entity this mutation targets under keyed coalescing, or `null`
  /// for records written without `mutate(entityKey: ...)` (including all
  /// rows persisted by 0.6.0).
  ///
  /// Persisted so replayed records coalesce under the same rules as fresh
  /// ones — see `PendingMutationRecord.entityKey` in `syncache`.
  TextColumn get entityKey => text().nullable()();

  /// The coalescing intent for [entityKey], stored as the [MutationKind]
  /// name (`'upsert' | 'delete'`); `null` exactly when [entityKey] is null.
  /// An unknown value is treated as a corrupted row by
  /// [DriftMutationOutbox.loadAll].
  TextColumn get mutationKind => text().nullable()();

  /// Stable idempotency key persisted so retries and crash-replay keep the
  /// identical id; `null` for rows persisted by 0.6.0.
  TextColumn get operationId => text().nullable()();

  /// JSON array of keys and patterns to invalidate once the server confirms
  /// the mutation, or `null` when there are none.
  TextColumn get invalidates => text().nullable()();

  /// JSON array of tags to invalidate once the server confirms the mutation,
  /// or `null` when there are none.
  TextColumn get invalidateTags => text().nullable()();

  @override
  String get tableName => 'mutation_outbox';

  @override
  Set<Column> get primaryKey => {id};
}

/// The shared drift database backing both `DriftStore` and
/// `DriftMutationOutbox`.
///
/// Cache entries, the tag index, and the mutation outbox live in **one
/// database** and therefore share **one connection**. This is the headline
/// advantage over the Hive backend: clearing the cache (`DriftStore.clear`)
/// leaves outbox records untouched, while a [SyncacheDriftDatabase.transaction]
/// can atomically combine cache writes and outbox writes — either both
/// commit or neither does.
///
/// ## Setup
///
/// ```dart
/// // Open one database …
/// final db = SyncacheDriftDatabase.openFile('path/to/app.sqlite');
/// // … and share it between the store and the outbox.
/// final store = DriftStore<String>(
///   db: db,
///   fromJson: (json) => User.fromJson(json),
///   toJson: (user) => user.toJson(),
/// );
/// final outbox = DriftMutationOutbox(db: db);
///
/// final cache = Syncache<String>(store: store, outbox: outbox);
/// ```
///
/// ## Flutter
///
/// This class uses `package:drift/native.dart` for its convenience
/// constructors ([openFile] and [inMemory]), which are available on
/// native platforms (mobile, desktop, server). Web builds can still
/// use the default constructor with a `WasmDatabase` executor.
///
/// See also:
/// - [DriftStore] for the `TaggableStore` implementation
/// - [DriftMutationOutbox] for the `MutationOutbox` implementation
@DriftDatabase(tables: [CacheEntries, CacheTags, MutationOutboxEntries])
class SyncacheDriftDatabase extends _$SyncacheDriftDatabase {
  /// Creates a database from an arbitrary drift [QueryExecutor].
  ///
  /// Use this constructor to plug in platform-specific executors (e.g. a
  /// `WasmDatabase` on the web). Prefer [openFile] or [inMemory] on native
  /// platforms.
  SyncacheDriftDatabase(super.e);

  /// Creates (or opens) a file-backed database at [path], running SQLite on
  /// a background isolate.
  ///
  /// Parent directories are created if necessary.
  ///
  /// The same file may be opened by several isolates. It uses a write-ahead
  /// log, so SQLite keeps `-wal` and `-shm` files next to it; close the
  /// database before copying the file.
  ///
  /// A database written by an older release upgrades in place: the missing
  /// nullable outbox columns are added with `ALTER TABLE`, so existing rows
  /// keep replaying with all new fields null. See [migration].
  SyncacheDriftDatabase.openFile(String path) : super(_openLazyFile(path));

  /// Creates an in-memory database (primarily useful for tests).
  ///
  /// The data lives only for the lifetime of this instance.
  SyncacheDriftDatabase.inMemory() : super(NativeDatabase.memory());

  static LazyDatabase _openLazyFile(String path) {
    return LazyDatabase(() async {
      final file = File(path);
      await file.parent.create(recursive: true);
      return NativeDatabase.createInBackground(file, setup: _configure);
    });
  }

  /// How long to wait for other connections before giving up with "database is
  /// locked". Generous, because a slow device can need seconds per commit and
  /// SQLite does not serve waiting connections in order.
  static const _lockWait = Duration(seconds: 30);

  /// Lets several connections use the file at once, e.g. the app and a
  /// background isolate: with a write-ahead log readers and the writer do not
  /// block each other, and a second writer waits its turn instead of failing
  /// with "database is locked".
  ///
  /// Waiting blocks only the database's own isolate.
  static DatabaseSetup get _configure => (db) {
        final waited = Stopwatch();
        // Not `PRAGMA busy_timeout`: it adds up the sleeps it asked for, not
        // the time that passed. On Android and Linux the Dart profiler, which
        // is on in debug builds, cuts those sleeps short, and a timeout of
        // seconds is over in a fraction of that.
        db.busyHandler = (attempts) {
          if (attempts == 0) {
            waited
              ..reset()
              ..start();
          }
          if (waited.elapsed > _lockWait) return false;
          sleep(const Duration(milliseconds: 10));
          return true;
        };

        // Switching a file to WAL does not always call the handler when
        // another connection is opening it too, so wait here as well.
        final switching = Stopwatch()..start();
        while (true) {
          try {
            db.execute('PRAGMA journal_mode = WAL');
            return;
          } on SqliteException catch (error) {
            const busy = 5;
            if (error.resultCode != busy || switching.elapsed > _lockWait) {
              rethrow;
            }
            sleep(const Duration(milliseconds: 10));
          }
        }
      };

  /// Creates the schema, or upgrades an older one in place.
  ///
  /// v2 (0.7.0) added `entity_key`, `mutation_kind`, and `operation_id` to
  /// `mutation_outbox`; v3 added `invalidates` and `invalidate_tags`. All are
  /// nullable, and `ADD COLUMN` never touches existing rows, so older records
  /// read back with those fields null and keep replaying.
  ///
  /// All steps run in **one transaction**. Connections opening the file
  /// together then wait for each other once instead of once per table, which
  /// on slow storage could take longer than the busy timeout.
  ///
  /// Every step is **idempotent**. A process killed before the version is
  /// stored leaves the steps done and the old `user_version` in place, and an
  /// app and its background isolate may open the file at the same moment and
  /// both do the work. In either case failing on "already exists" would make
  /// the database unusable, so steps that are already done are skipped.
  @override
  MigrationStrategy get migration => MigrationStrategy(
        onCreate: (m) => transaction(() async {
          for (final entity in allSchemaEntities) {
            if (entity is TableInfo) {
              await m.createTable(entity);
            } else if (entity is Index) {
              await customStatement(
                entity.createStatementsByDialect[SqlDialect.sqlite]!
                    .replaceFirst(
                  'CREATE INDEX',
                  'CREATE INDEX IF NOT EXISTS',
                ),
              );
            } else {
              await m.create(entity);
            }
          }
        }),
        onUpgrade: (m, from, to) => transaction(() async {
          final outbox = mutationOutboxEntries;
          if (from < 2) {
            await _addOutboxColumn(m, outbox.entityKey);
            await _addOutboxColumn(m, outbox.mutationKind);
            await _addOutboxColumn(m, outbox.operationId);
          }
          if (from < 3) {
            await _addOutboxColumn(m, outbox.invalidates);
            await _addOutboxColumn(m, outbox.invalidateTags);
          }
        }),
      );

  Future<void> _addOutboxColumn(Migrator m, GeneratedColumn column) async {
    if (await _hasOutboxColumn(column.name)) return;
    await m.addColumn(mutationOutboxEntries, column);
  }

  /// Whether the file has the column, read from the file itself instead of
  /// assumed from its version.
  Future<bool> _hasOutboxColumn(String name) async {
    final rows = await customSelect('PRAGMA table_info(mutation_outbox)').get();
    return rows.any((row) => row.data['name'] == name);
  }

  @override
  int get schemaVersion => 3;
}
