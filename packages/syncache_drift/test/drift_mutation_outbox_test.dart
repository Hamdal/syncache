import 'dart:io';

import 'package:syncache/syncache.dart';
import 'package:syncache_drift/syncache_drift.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('drift_outbox_test_');
  });

  tearDownAll(() async {
    await tempDir.delete(recursive: true);
  });

  String pathFor(String name) => '${tempDir.path}/$name.sqlite';

  PendingMutationRecord record(
    String id,
    int seq, {
    String key = 'k',
    Map<String, Object?> payload = const {'op': 'x'},
  }) =>
      PendingMutationRecord(
        id: id,
        key: key,
        seq: seq,
        payload: payload,
        queuedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000 + seq),
      );

  group('DriftMutationOutbox', () {
    test('saves, loads in seq order, deletes, and clears', () async {
      final outbox = DriftMutationOutbox(db: SyncacheDriftDatabase.inMemory());
      addTearDown(outbox.close);

      await outbox.save(record('b', 2));
      await outbox.save(record('a', 1));

      var all = await outbox.loadAll();
      expect(
        all.map((r) => r.id).toList(),
        ['a', 'b'],
        reason: 'loadAll is ordered by seq',
      );
      expect(all.first.payload, {'op': 'x'});
      expect(all.first.key, 'k');
      expect(
        all.first.queuedAt,
        DateTime.fromMillisecondsSinceEpoch(1700000000001),
      );

      await outbox.delete('a');
      all = await outbox.loadAll();
      expect(all.map((r) => r.id), ['b']);

      await outbox.clear();
      expect(await outbox.loadAll(), isEmpty);
    });

    test('delete of a missing id is a no-op', () async {
      final outbox = DriftMutationOutbox(db: SyncacheDriftDatabase.inMemory());
      addTearDown(outbox.close);

      await outbox.delete('ghost');
      expect(await outbox.loadAll(), isEmpty);
    });

    test('save replaces an existing record with the same id', () async {
      final outbox = DriftMutationOutbox(db: SyncacheDriftDatabase.inMemory());
      addTearDown(outbox.close);

      await outbox.save(record('a', 1));
      await outbox.save(record('a', 5, payload: {'op': 'y'}));

      final all = await outbox.loadAll();
      expect(all, hasLength(1));
      expect(all.single.seq, 5);
      expect(all.single.payload, {'op': 'y'});
    });

    test('records persist across close/reopen (durability)', () async {
      final path = pathFor('durability');
      final outbox1 = DriftMutationOutbox(
        db: SyncacheDriftDatabase.openFile(path),
      );
      await outbox1.save(record('a', 1));
      await outbox1.save(record('b', 2));
      await outbox1.close();

      final outbox2 = DriftMutationOutbox(
        db: SyncacheDriftDatabase.openFile(path),
      );
      addTearDown(outbox2.close);
      final all = await outbox2.loadAll();
      expect(all.map((r) => r.id), ['a', 'b']);
    });

    test('optimisticSnapshot survives close/reopen', () async {
      final path = pathFor('optimistic_snapshot');
      final outbox1 = DriftMutationOutbox(
        db: SyncacheDriftDatabase.openFile(path),
      );
      await outbox1.save(record('a', 1, payload: {'op': 'x'}));
      await outbox1.save(
        PendingMutationRecord(
          id: 'b',
          key: 'k',
          seq: 2,
          payload: {'op': 'y'},
          queuedAt: DateTime.now(),
          optimisticSnapshot: {
            'name': 'Ada',
            'tags': [1, 2],
          },
        ),
      );
      await outbox1.close();

      final outbox2 = DriftMutationOutbox(
        db: SyncacheDriftDatabase.openFile(path),
      );
      addTearDown(outbox2.close);
      final all = await outbox2.loadAll();
      expect(all, hasLength(2));
      expect(
        all[0].optimisticSnapshot,
        isNull,
        reason: 'records saved without a snapshot stay null',
      );
      expect(
        all[1].optimisticSnapshot,
        {
          'name': 'Ada',
          'tags': [1, 2],
        },
      );
    });

    test('corrupted records are skipped and reported, not crashed on',
        () async {
      final errors = <Object>[];
      final db = SyncacheDriftDatabase.inMemory();
      final outbox = DriftMutationOutbox(db: db, onError: errors.add);
      addTearDown(outbox.close);

      // A well-formed record through the public API …
      await outbox.save(record('good', 1));
      // … and a malformed row written directly into the table.
      await db.into(db.mutationOutboxEntries).insert(
            MutationOutboxEntriesCompanion.insert(
              id: 'bad',
              key: 'k',
              seq: 2,
              payload: 'not-json{',
              queuedAt: 1700000000000,
            ),
          );

      final all = await outbox.loadAll();
      expect(
        all.map((r) => r.id),
        ['good'],
        reason: 'the good record survives, the bad one is skipped',
      );
      expect(errors, hasLength(1));
    });

    test('non-object JSON payloads are treated as corruption', () async {
      final errors = <Object>[];
      final db = SyncacheDriftDatabase.inMemory();
      final outbox = DriftMutationOutbox(db: db, onError: errors.add);
      addTearDown(outbox.close);

      await outbox.save(record('good', 1));
      await db.into(db.mutationOutboxEntries).insert(
            MutationOutboxEntriesCompanion.insert(
              id: 'bad',
              key: 'k',
              seq: 2,
              payload: '[1,2]',
              queuedAt: 1700000000000,
            ),
          );

      final all = await outbox.loadAll();
      expect(all.map((r) => r.id), ['good']);
      expect(errors, hasLength(1));
    });

    test('operations throw after close', () async {
      final outbox = DriftMutationOutbox(db: SyncacheDriftDatabase.inMemory());
      await outbox.close();
      await outbox.close(); // idempotent

      expect(outbox.isClosed, isTrue);
      expect(outbox.isOpen, isFalse);
      await expectLater(outbox.save(record('a', 1)), throwsStateError);
      await expectLater(outbox.delete('a'), throwsStateError);
      await expectLater(outbox.loadAll(), throwsStateError);
    });

    group('0.7.0 record fields (entityKey / mutationKind / operationId)', () {
      PendingMutationRecord coalescingRecord(
        String id,
        int seq, {
        MutationKind kind = MutationKind.upsert,
        String entityKey = 'note:42',
        String? operationId = 'op-1',
      }) =>
          PendingMutationRecord(
            id: id,
            key: 'k',
            seq: seq,
            payload: {'op': kind.name, 'n': seq},
            queuedAt: DateTime.fromMillisecondsSinceEpoch(
              1700000000000 + seq,
            ),
            entityKey: entityKey,
            mutationKind: kind,
            operationId: operationId,
          );

      test('new fields round-trip through save/loadAll', () async {
        final outbox =
            DriftMutationOutbox(db: SyncacheDriftDatabase.inMemory());
        addTearDown(outbox.close);

        await outbox.save(coalescingRecord('a', 1));
        await outbox.save(
          coalescingRecord(
            'b',
            2,
            kind: MutationKind.delete,
            entityKey: 'note:7',
            operationId: 'op-2',
          ),
        );
        await outbox.save(record('plain', 3));

        final all = await outbox.loadAll();
        expect(all.map((r) => r.id), ['a', 'b', 'plain']);
        expect(all[0].entityKey, 'note:42');
        expect(all[0].mutationKind, MutationKind.upsert);
        expect(all[0].operationId, 'op-1');
        expect(all[1].entityKey, 'note:7');
        expect(all[1].mutationKind, MutationKind.delete);
        expect(all[1].operationId, 'op-2');
        expect(
          all[2].entityKey,
          isNull,
          reason: 'records enqueued without coalescing decode back to null',
        );
        expect(all[2].mutationKind, isNull);
        expect(all[2].operationId, isNull);
      });

      test('a v2 (0.7) database gains the invalidation columns', () async {
        final path = pathFor('migration_v2_v3');
        final old = SyncacheDriftDatabase.openFile(path);
        for (final column in ['invalidates', 'invalidate_tags']) {
          await old.customStatement(
            'ALTER TABLE mutation_outbox DROP COLUMN $column',
          );
        }
        await old.customStatement(
          'INSERT INTO mutation_outbox '
          '(id, key, seq, payload, queued_at, entity_key, mutation_kind, '
          "operation_id) VALUES ('old', 'k', 1, '{}', 1, 'e', 'upsert', 'op')",
        );
        await old.customStatement('PRAGMA user_version = 2');
        await old.close();

        final outbox = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        await outbox.save(
          PendingMutationRecord(
            id: 'new',
            key: 'k',
            seq: 2,
            payload: const {},
            queuedAt: DateTime.fromMillisecondsSinceEpoch(2),
            invalidates: const ['list:*', 'x'],
            invalidateTags: const ['t'],
          ),
        );
        await outbox.close();

        final reopened = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        addTearDown(reopened.close);
        final [first, second] = await reopened.loadAll();
        expect(first.operationId, 'op');
        expect(first.invalidates, isNull);
        expect(first.invalidateTags, isNull);
        expect(second.invalidates, ['list:*', 'x']);
        expect(second.invalidateTags, ['t']);
      });

      test('malformed invalidations are reported via onError', () async {
        final errors = <Object>[];
        final db = SyncacheDriftDatabase.inMemory();
        final outbox = DriftMutationOutbox(db: db, onError: errors.add);
        addTearDown(outbox.close);
        await db.customStatement(
          'INSERT INTO mutation_outbox '
          '(id, key, seq, payload, queued_at, invalidates) '
          "VALUES ('bad', 'k', 1, '{}', 1, '[1]')",
        );
        expect(await outbox.loadAll(), isEmpty);
        expect(errors.single, isA<FormatException>());
      });

      test('v1 (0.6.0) database migrates; old rows replay with nulls',
          () async {
        final path = pathFor('migration_v1_v2');

        // Build the state a real 0.6.0 → 0.7.0 upgrade starts from: a
        // schema-v1 database whose `mutation_outbox` table predates the
        // new columns, holding a 0.6.0-shape row.
        final bootstrap = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        final bootstrapDb = bootstrap.db;
        await bootstrapDb.customStatement('DROP TABLE mutation_outbox');
        await bootstrapDb.customStatement(
          'CREATE TABLE "mutation_outbox" ('
          '"id" TEXT NOT NULL PRIMARY KEY, '
          '"key" TEXT NOT NULL, '
          '"seq" INTEGER NOT NULL, '
          '"payload" TEXT NOT NULL, '
          '"queued_at" INTEGER NOT NULL, '
          '"optimistic_snapshot" TEXT NULL)',
        );
        await bootstrapDb
            .customStatement('CREATE INDEX mutation_outbox_seq_idx '
                'ON mutation_outbox (seq)');
        await bootstrapDb.customStatement(
          "INSERT INTO mutation_outbox "
          "(id, key, seq, payload, queued_at, optimistic_snapshot) "
          "VALUES ('legacy', 'k', 1, '{\"op\":\"x\"}', 1700000000000, NULL)",
        );
        await bootstrapDb.customStatement('PRAGMA user_version = 1');
        await bootstrap.close();

        // Reopening runs the 1 → 2 migration in place.
        final outbox = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        addTearDown(outbox.close);
        final all = await outbox.loadAll();
        expect(
          all,
          hasLength(1),
          reason: 'the 0.6.0 row survives the migration',
        );
        expect(all.single.id, 'legacy');
        expect(all.single.entityKey, isNull);
        expect(all.single.mutationKind, isNull);
        expect(all.single.operationId, isNull);

        // New-shape records coexist with the migrated one.
        await outbox.save(coalescingRecord('new', 2));
        await outbox.close();

        // A second open after the migration is a no-op.
        final reopened = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        addTearDown(reopened.close);
        final all2 = await reopened.loadAll();
        expect(all2.map((r) => r.id), ['legacy', 'new']);
        expect(all2.first.entityKey, isNull);
        expect(
          all2.last.operationId,
          'op-1',
          reason: 'new records persist their fields across reopen',
        );

        // The migrated columns have the declared shape: TEXT, nullable —
        // v1 rows must keep decoding with nulls, never null-spoofed.
        final columns = await reopened.db
            .customSelect('PRAGMA table_info(mutation_outbox)')
            .get();
        final byName = {
          for (final row in columns)
            row.data['name'] as String: (
              type: row.data['type'] as String,
              notnull: row.data['notnull'] as int,
            ),
        };
        for (final column in const [
          'entity_key',
          'mutation_kind',
          'operation_id',
        ]) {
          expect(
            byName[column]?.type,
            'TEXT',
            reason: '$column must be TEXT',
          );
          expect(
            byName[column]?.notnull,
            0,
            reason: '$column must be nullable',
          );
        }
        // The pre-existing seq index survived the ALTER TABLE ADD COLUMNs.
        final indexes = await reopened.db
            .customSelect('PRAGMA index_list(mutation_outbox)')
            .get();
        expect(
          indexes.map((row) => row.data['name']),
          contains('mutation_outbox_seq_idx'),
          reason: 'ALTER TABLE ADD COLUMN preserves the table’s indexes',
        );
      });

      test(
          'interrupted migration resumes: v1 file with entity_key already '
          'added reopens cleanly instead of bricking the database', () async {
        // The crash state the idempotent migration must survive: the process died
        // between the ALTERs — one column landed, user_version still 1.
        // A blind re-run would fail with `duplicate column name` on every
        // subsequent launch, permanently wedging cache AND outbox.
        final path = pathFor('migration_interrupted');
        final bootstrap = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        final bootstrapDb = bootstrap.db;
        await bootstrapDb.customStatement('DROP TABLE mutation_outbox');
        await bootstrapDb.customStatement(
          'CREATE TABLE "mutation_outbox" ('
          '"id" TEXT NOT NULL PRIMARY KEY, '
          '"key" TEXT NOT NULL, '
          '"seq" INTEGER NOT NULL, '
          '"payload" TEXT NOT NULL, '
          '"queued_at" INTEGER NOT NULL, '
          '"optimistic_snapshot" TEXT NULL, '
          '"entity_key" TEXT NULL)',
        );
        await bootstrapDb
            .customStatement('CREATE INDEX mutation_outbox_seq_idx '
                'ON mutation_outbox (seq)');
        await bootstrapDb.customStatement(
          "INSERT INTO mutation_outbox "
          "(id, key, seq, payload, queued_at, optimistic_snapshot, entity_key) "
          "VALUES ('legacy', 'k', 1, '{\"op\":\"x\"}', 1700000000000, NULL, "
          "NULL)",
        );
        await bootstrapDb.customStatement('PRAGMA user_version = 1');
        await bootstrap.close();

        // Reopening must resume the migration — not crash on the
        // already-present column.
        final outbox = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );
        addTearDown(outbox.close);
        final all = await outbox.loadAll();
        expect(all, hasLength(1), reason: 'the legacy row survives');
        expect(all.single.entityKey, isNull);
        expect(all.single.mutationKind, isNull);
        expect(all.single.operationId, isNull);

        // The database is fully usable going forward.
        await outbox.save(record('post', 2));
        expect((await outbox.loadAll()).map((r) => r.id), ['legacy', 'post']);
      });

      test(
          'unknown mutationKind is corrupted: skipped and reported via onError',
          () async {
        final errors = <Object>[];
        final db = SyncacheDriftDatabase.inMemory();
        final outbox = DriftMutationOutbox(db: db, onError: errors.add);
        addTearDown(outbox.close);

        await outbox.save(record('good', 1));
        // A row whose mutation_kind is not a MutationKind name — e.g. from
        // a newer schema. Written directly to keep it out of the API.
        await db.customStatement(
          "INSERT INTO mutation_outbox "
          "(id, key, seq, payload, queued_at, entity_key, mutation_kind) "
          "VALUES ('bad-kind', 'k', 2, '{}', 1700000000001, 'note:42', "
          "'archive')",
        );

        final all = await outbox.loadAll();
        expect(
          all.map((r) => r.id),
          ['good'],
          reason: 'the unknown kind never silently drops its coalescing axis',
        );
        expect(errors, hasLength(1));
        expect(errors.single, isA<FormatException>());
      });

      test(
          'half-paired entityKey/mutationKind rows are corrupted: skipped '
          'and reported via onError, not wedged through recovery forever',
          () async {
        final errors = <Object>[];
        final db = SyncacheDriftDatabase.inMemory();
        final outbox = DriftMutationOutbox(db: db, onError: errors.add);
        addTearDown(outbox.close);

        await outbox.save(record('good', 1));
        // entityKey without mutationKind (e.g. a partially-written row).
        await db.customStatement(
          "INSERT INTO mutation_outbox "
          "(id, key, seq, payload, queued_at, entity_key) "
          "VALUES ('half-a', 'k', 2, '{}', 1700000000001, 'note:42')",
        );
        // mutationKind without entityKey.
        await db.customStatement(
          "INSERT INTO mutation_outbox "
          "(id, key, seq, payload, queued_at, mutation_kind) "
          "VALUES ('half-b', 'k', 3, '{}', 1700000000002, 'upsert')",
        );

        final all = await outbox.loadAll();
        expect(
          all.map((r) => r.id),
          ['good'],
          reason: 'a record carrying only one half of the pair is '
              'malformed (PendingMutationRecord pairing invariant) and '
              'must surface at the adapter, not wedge through recovery',
        );
        expect(errors, hasLength(2));
        expect(errors.every((e) => e is FormatException), isTrue);
      });

      test('loadAll orders by the composite (seq, queuedAt, id)', () async {
        final outbox =
            DriftMutationOutbox(db: SyncacheDriftDatabase.inMemory());
        addTearDown(outbox.close);

        final base = DateTime.fromMillisecondsSinceEpoch(1700000000000);
        Future<PendingMutationRecord> at(
          String id,
          int seq,
          DateTime queuedAt,
        ) async {
          final r = PendingMutationRecord(
            id: id,
            key: 'k',
            seq: seq,
            payload: const {},
            queuedAt: queuedAt,
          );
          await outbox.save(r);
          return r;
        }

        // Deliberately saved out of the expected final order.
        await at('m', 5, base.add(const Duration(milliseconds: 2)));
        await at('a', 5, base);
        await at('z', 5, base);
        await at('s', 4, base.add(const Duration(hours: 1)));

        final all = await outbox.loadAll();
        expect(
          all.map((r) => r.id),
          ['s', 'a', 'z', 'm'],
          reason: 'seq first, then queuedAt for equal seqs, then id',
        );
      });

      test(
          'entityKey, mutationKind, and operationId survive a restart '
          'through Syncache recovery', () async {
        final path = pathFor('restart_coalescing_fields');
        final outbox1 = DriftMutationOutbox(
          db: SyncacheDriftDatabase.openFile(path),
        );

        // Session 1: offline, enqueue a keyed-coalescing mutation. The
        // operation id is auto-generated and must be persisted as-is.
        final store1 = DriftStore<String>(
          db: outbox1.db,
          fromJson: (json) => json['value'] as String,
          toJson: (value) => {'value': value},
        );
        final offline = Syncache<String>(
          store: store1,
          network: const _Offline(),
          outbox: outbox1,
        );
        await offline.set(key: 'notes', value: 'v0');
        await offline.mutate(
          key: 'notes',
          entityKey: 'note:42',
          mutationKind: MutationKind.upsert,
          mutation: Mutation<String>(
            apply: (_) => 'v1',
            send: (ctx) async => const MutationVerdict.applied('v1-server'),
          ),
          payload: {'op': 'update'},
        );
        final persisted = await outbox1.loadAll();
        expect(persisted, hasLength(1));
        expect(persisted.single.entityKey, 'note:42');
        expect(persisted.single.mutationKind, MutationKind.upsert);
        final originalOperationId = persisted.single.operationId;
        expect(originalOperationId, isNotNull);
        offline.dispose();
        await store1.close();
        await outbox1.close();

        // Session 2: fresh cache + outbox over the same database, online.
        final db2 = SyncacheDriftDatabase.openFile(path);
        final outbox2 = DriftMutationOutbox(db: db2);
        addTearDown(outbox2.close);
        final store2 = DriftStore<String>(
          db: db2,
          fromJson: (json) => json['value'] as String,
          toJson: (value) => {'value': value},
        );

        final online = Syncache<String>(store: store2, outbox: outbox2);
        addTearDown(online.dispose);
        final recoveredRecords = <PendingMutationRecord>[];
        final sendContexts = <MutationSendContext<String>>[];
        final restored = await online.recoverPendingMutations(
          (r) {
            recoveredRecords.add(r);
            return Future.value(
              Mutation<String>(
                apply: (_) => 'v1',
                send: (ctx) async {
                  sendContexts.add(ctx);
                  return const MutationVerdict.applied('v1-server');
                },
              ),
            );
          },
        );

        expect(restored, 1);
        expect(recoveredRecords.single.entityKey, 'note:42');
        expect(recoveredRecords.single.mutationKind, MutationKind.upsert);
        expect(
          recoveredRecords.single.operationId,
          originalOperationId,
          reason: 'the persisted id is replayed byte-identical',
        );
        expect(sendContexts.single.entityKey, 'note:42');
        expect(sendContexts.single.mutationKind, MutationKind.upsert);
        expect(sendContexts.single.operationId, originalOperationId);

        // Pump until the replay drains and the record is deleted.
        for (var i = 0; i < 200 && (await outbox2.loadAll()).isNotEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        expect(await outbox2.loadAll(), isEmpty);
      });
    });

    test('full cycle with Syncache: offline queue survives a restart',
        () async {
      final path = pathFor('full_cycle');
      final outbox1 = DriftMutationOutbox(
        db: SyncacheDriftDatabase.openFile(path),
      );

      // Session 1: offline cache with a drift-backed taggable store.
      final store1 = DriftStore<String>(
        db: outbox1.db,
        fromJson: (json) => json['value'] as String,
        toJson: (value) => {'value': value},
      );
      final offline = Syncache<String>(
        store: store1,
        network: const _Offline(),
        outbox: outbox1,
      );
      await offline.set(key: 'k', value: 'v0');
      await offline.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'v1',
          send: (ctx) async => const MutationVerdict.applied('v1-server'),
        ),
        payload: {'op': 'update', 'n': 1},
      );
      expect(await outbox1.loadAll(), hasLength(1));
      offline.dispose();
      await store1.close();
      await outbox1.close();

      // Session 2: fresh cache + outbox over the same database, online.
      final db2 = SyncacheDriftDatabase.openFile(path);
      final outbox2 = DriftMutationOutbox(db: db2);
      addTearDown(outbox2.close);
      final store2 = DriftStore<String>(
        db: db2,
        fromJson: (json) => json['value'] as String,
        toJson: (value) => {'value': value},
      );

      final online = Syncache<String>(store: store2, outbox: outbox2);
      addTearDown(online.dispose);
      final restored = await online.recoverPendingMutations(
        (r) async => Mutation<String>(
          apply: (_) => 'v${r.payload['n']}',
          send: (ctx) async => const MutationVerdict.applied('v1-server'),
        ),
      );

      expect(restored, 1);
      // Replay drains asynchronously (real SQLite IO on a background
      // isolate); pump until the processing pass has deleted the record.
      for (var i = 0; i < 200 && (await outbox2.loadAll()).isNotEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(
        await outbox2.loadAll(),
        isEmpty,
        reason: 'the replayed mutation synced and its record was removed',
      );
      final cached = await store2.read('k');
      expect(cached!.value, 'v1-server');
    });
  });
}

class _Offline implements Network {
  const _Offline();

  @override
  bool get isOnline => false;
}
