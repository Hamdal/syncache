import 'dart:io';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';
import 'package:syncache_hive/syncache_hive.dart';
import 'package:test/test.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('hive_outbox_test_');
    Hive.init(tempDir.path);
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  group('HiveMutationOutbox', () {
    String boxName() => 'outbox_${DateTime.now().millisecondsSinceEpoch}';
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

    test('saves, loads in seq order, deletes, and clears', () async {
      final outbox = await HiveMutationOutbox.open(boxName: boxName());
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

    test('save replaces an existing record with the same id', () async {
      final outbox = await HiveMutationOutbox.open(boxName: boxName());
      addTearDown(outbox.close);

      await outbox.save(record('a', 1));
      await outbox.save(record('a', 5, payload: {'op': 'y'}));

      final all = await outbox.loadAll();
      expect(all, hasLength(1));
      expect(all.single.seq, 5);
      expect(all.single.payload, {'op': 'y'});
    });

    test('records persist across close/reopen (durability)', () async {
      final name = boxName();
      final outbox = await HiveMutationOutbox.open(boxName: name);
      await outbox.save(record('a', 1));
      await outbox.save(record('b', 2));
      await outbox.close();

      final reopened = await HiveMutationOutbox.open(boxName: name);
      addTearDown(reopened.close);
      final all = await reopened.loadAll();
      expect(all.map((r) => r.id), ['a', 'b']);
    });

    test('optimisticSnapshot survives close/reopen', () async {
      final name = boxName();
      final outbox = await HiveMutationOutbox.open(boxName: name);
      await outbox.save(record('a', 1, payload: {'op': 'x'}));
      await outbox.save(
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
      await outbox.close();

      final reopened = await HiveMutationOutbox.open(boxName: name);
      addTearDown(reopened.close);
      final all = await reopened.loadAll();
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
      final name = boxName();
      final box = await Hive.openBox<Map<dynamic, dynamic>>(name);
      // Write a well-formed record and a malformed one directly.
      await box.put('good', {
        'id': 'good',
        'key': 'k',
        'seq': 1,
        'payload': {'op': 'x'},
        'queuedAtMs': 1700000000000,
      });
      await box.put('bad', {'seq': 'not-an-int'});
      await box.close();

      final errors = <Object>[];
      final outbox = await HiveMutationOutbox.open(
        boxName: name,
        onError: errors.add,
      );
      addTearDown(outbox.close);

      final all = await outbox.loadAll();
      expect(
        all.map((r) => r.id),
        ['good'],
        reason: 'the good record survives, the bad one is skipped',
      );
      expect(errors, hasLength(1));
    });

    test('operations throw after close', () async {
      final outbox = await HiveMutationOutbox.open(boxName: boxName());
      await outbox.close();
      expect(outbox.isClosed, isTrue);
      expect(outbox.isOpen, isFalse);
      expect(() => outbox.save(record('a', 1)), throwsStateError);
    });

    group('invalidations', () {
      PendingMutationRecord invalidating() => PendingMutationRecord(
            id: 'a',
            key: 'k',
            seq: 1,
            payload: const {},
            queuedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
            invalidates: const ['list:*', 'x'],
            invalidateTags: const ['t'],
          );

      test('survive closing and reopening the box', () async {
        final name = boxName();
        final outbox = await HiveMutationOutbox.open(boxName: name);
        await outbox.save(invalidating());
        await outbox.save(record('plain', 2));
        await outbox.close();

        final reopened = await HiveMutationOutbox.open(boxName: name);
        addTearDown(reopened.close);
        final all = await reopened.loadAll();
        expect(all.first.invalidates, ['list:*', 'x']);
        expect(all.first.invalidateTags, ['t']);
        expect(all.last.invalidates, isNull);
        expect(all.last.invalidateTags, isNull);
      });

      test('malformed ones are reported via onError', () async {
        final name = boxName();
        final box = await Hive.openBox<Map<dynamic, dynamic>>(name);
        await box.put('bad', {
          'id': 'bad',
          'key': 'k',
          'seq': 1,
          'payload': <String, Object?>{},
          'queuedAtMs': 1700000000000,
          'invalidates': [1],
        });
        await box.close();

        final errors = <Object>[];
        final outbox = await HiveMutationOutbox.open(
          boxName: name,
          onError: errors.add,
        );
        addTearDown(outbox.close);
        expect(await outbox.loadAll(), isEmpty);
        expect(errors.single, isA<FormatException>());
      });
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
        final outbox = await HiveMutationOutbox.open(boxName: boxName());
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

      test('records written by 0.6.0 (absent keys) replay with nulls',
          () async {
        final name = boxName();
        final box = await Hive.openBox<Map<dynamic, dynamic>>(name);
        // Exactly the shape 0.6.0 wrote — no entityKey/mutationKind/operationId.
        await box.put('legacy', {
          'id': 'legacy',
          'key': 'k',
          'seq': 1,
          'payload': {'op': 'x'},
          'queuedAtMs': 1700000000000,
        });
        await box.close();

        final outbox = await HiveMutationOutbox.open(boxName: name);
        addTearDown(outbox.close);

        final all = await outbox.loadAll();
        expect(all, hasLength(1), reason: '0.6.0 records keep replaying');
        expect(all.single.entityKey, isNull);
        expect(all.single.mutationKind, isNull);
        expect(all.single.operationId, isNull);
        expect(all.single.payload, {'op': 'x'});
        expect(
          all.single.queuedAt,
          DateTime.fromMillisecondsSinceEpoch(1700000000000),
        );
      });

      test(
          'unknown mutationKind is corrupted: skipped and reported via onError',
          () async {
        final name = boxName();
        final box = await Hive.openBox<Map<dynamic, dynamic>>(name);
        await box.put('good', {
          'id': 'good',
          'key': 'k',
          'seq': 1,
          'payload': {'op': 'x'},
          'queuedAtMs': 1700000000000,
        });
        await box.put('bad-kind', {
          'id': 'bad-kind',
          'key': 'k',
          'seq': 2,
          'payload': {'op': 'x'},
          'queuedAtMs': 1700000000001,
          'entityKey': 'note:42',
          'mutationKind': 'archive', // not a MutationKind name
        });
        await box.close();

        final errors = <Object>[];
        final outbox = await HiveMutationOutbox.open(
          boxName: name,
          onError: errors.add,
        );
        addTearDown(outbox.close);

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
          'half-paired entityKey/mutationKind records are corrupted: '
          'skipped and reported via onError, not wedged through recovery '
          'forever', () async {
        final name = boxName();
        final box = await Hive.openBox<Map<dynamic, dynamic>>(name);
        await box.put('good', {
          'id': 'good',
          'key': 'k',
          'seq': 1,
          'payload': {'op': 'x'},
          'queuedAtMs': 1700000000000,
        });
        // entityKey without mutationKind (e.g. a partially-written map).
        await box.put('half-a', {
          'id': 'half-a',
          'key': 'k',
          'seq': 2,
          'payload': {'op': 'x'},
          'queuedAtMs': 1700000000001,
          'entityKey': 'note:42',
        });
        // mutationKind without entityKey.
        await box.put('half-b', {
          'id': 'half-b',
          'key': 'k',
          'seq': 3,
          'payload': {'op': 'x'},
          'queuedAtMs': 1700000000002,
          'mutationKind': 'upsert',
        });
        await box.close();

        final errors = <Object>[];
        final outbox = await HiveMutationOutbox.open(
          boxName: name,
          onError: errors.add,
        );
        addTearDown(outbox.close);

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
        final outbox = await HiveMutationOutbox.open(boxName: boxName());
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
        final name = boxName();
        final outbox = await HiveMutationOutbox.open(boxName: name);

        // Session 1: offline, enqueue a keyed-coalescing mutation. The
        // operation id is auto-generated and must be persisted as-is.
        final store1 = await HiveStore.open<String>(
          boxName: '${name}_cache',
          fromJson: (json) => json['value'] as String,
          toJson: (value) => {'value': value},
        );
        final offline = Syncache<String>(
          store: store1,
          network: const _Offline(),
          outbox: outbox,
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
        final persisted = await outbox.loadAll();
        expect(persisted, hasLength(1));
        expect(persisted.single.entityKey, 'note:42');
        expect(persisted.single.mutationKind, MutationKind.upsert);
        final originalOperationId = persisted.single.operationId;
        expect(originalOperationId, isNotNull);
        offline.dispose();
        await store1.close();
        await outbox.close();

        // Session 2: fresh cache + outbox over the same boxes, online.
        final outbox2 = await HiveMutationOutbox.open(boxName: name);
        addTearDown(outbox2.close);
        final store2 = await HiveStore.open<String>(
          boxName: '${name}_cache',
          fromJson: (json) => json['value'] as String,
          toJson: (value) => {'value': value},
        );
        addTearDown(store2.close);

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
          await Future<void>.delayed(Duration.zero);
        }
        expect(await outbox2.loadAll(), isEmpty);
      });
    });

    test('full cycle with Syncache: offline queue survives a restart',
        () async {
      final name = boxName();
      final outbox = await HiveMutationOutbox.open(boxName: name);

      // Session 1: offline cache with a Hive-backed taggable store.
      final store1 = await HiveStore.open<String>(
        boxName: '${name}_cache',
        fromJson: (json) => json['value'] as String,
        toJson: (value) => {'value': value},
      );
      final offline = Syncache<String>(
        store: store1,
        network: const _Offline(),
        outbox: outbox,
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
      expect(await outbox.loadAll(), hasLength(1));
      offline.dispose();
      await store1.close();
      await outbox.close();

      // Session 2: fresh cache + outbox over the same boxes, online.
      final outbox2 = await HiveMutationOutbox.open(boxName: name);
      addTearDown(outbox2.close);
      final store2 = await HiveStore.open<String>(
        boxName: '${name}_cache',
        fromJson: (json) => json['value'] as String,
        toJson: (value) => {'value': value},
      );
      addTearDown(store2.close);

      final online = Syncache<String>(store: store2, outbox: outbox2);
      addTearDown(online.dispose);
      final restored = await online.recoverPendingMutations(
        (r) async => Mutation<String>(
          apply: (_) => 'v${r.payload['n']}',
          send: (ctx) async => const MutationVerdict.applied('v1-server'),
        ),
      );

      expect(restored, 1);
      // Replay drains asynchronously (real Hive IO).
      await online.isSyncedStream
          .firstWhere((synced) => synced)
          .timeout(const Duration(seconds: 20));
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
