import 'dart:io';
import 'dart:isolate';

import 'package:syncache/syncache.dart';
import 'package:syncache_drift/syncache_drift.dart';
import 'package:test/test.dart';

Future<int> _saveMany(String path, String prefix, int count) =>
    Isolate.run(() async {
      final outbox =
          DriftMutationOutbox(db: SyncacheDriftDatabase.openFile(path));
      var failures = 0;
      for (var i = 0; i < count; i++) {
        try {
          await outbox.save(
            PendingMutationRecord(
              id: '$prefix$i',
              key: 'k',
              seq: i,
              payload: const {},
              queuedAt: DateTime(2026),
            ),
          );
        } catch (_) {
          failures++;
        }
      }
      await outbox.close();
      return failures;
    });

void main() {
  test('two isolates can write to the same file', () async {
    final directory = await Directory.systemTemp.createTemp('drift_shared_');
    addTearDown(() => directory.delete(recursive: true));
    final path = '${directory.path}/app.sqlite';
    final db = SyncacheDriftDatabase.openFile(path);
    final outbox = DriftMutationOutbox(db: db);
    await outbox.loadAll();

    final failures = await Future.wait([
      _saveMany(path, 'a', 150),
      _saveMany(path, 'b', 150),
    ]);

    expect(failures, [0, 0]);
    expect(await outbox.loadAll(), hasLength(300));
    await outbox.close();
  });

  test('deletes more keys than SQLite allows variables', () async {
    final db = SyncacheDriftDatabase.inMemory();
    final store = DriftStore<String>(
      db: db,
      fromJson: (json) => json['v'] as String,
      toJson: (value) => {'v': value},
    );
    addTearDown(store.close);
    await db.customStatement(
      'WITH RECURSIVE n(i) AS '
      '(SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 40000) '
      'INSERT INTO cache(key, value, version, stored_at) '
      "SELECT 'A:' || i, '{}', 1, 0 FROM n",
    );
    await store.writeWithTags(
      'B:1',
      Stored(
        value: 'kept',
        meta: Metadata(version: 1, storedAt: DateTime(2026)),
      ),
      ['tag'],
    );

    await store.deleteByPattern('A:*');

    expect(await store.keys(), ['B:1']);
    expect(await store.getKeysByTag('tag'), ['B:1']);
  });
}
