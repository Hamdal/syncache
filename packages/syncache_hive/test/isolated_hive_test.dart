import 'dart:io';
import 'dart:isolate';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';
import 'package:syncache_hive/syncache_hive.dart';
import 'package:test/test.dart';

// Shared conformance suite, canonical copy lives in the core package.
import '../../syncache/test/taggable_store_conformance.dart';

/// Hands the port of the shared Hive isolate around by hand; Flutter apps get
/// this from `IsolatedHive.initFlutter()`.
class _Ports extends IsolateNameServer {
  _Ports([this.port]);

  SendPort? port;

  @override
  dynamic lookupPortByName(String name) => port;

  @override
  bool registerPortWithName(dynamic port, String name) {
    this.port = port as SendPort;
    return true;
  }

  @override
  bool removePortNameMapping(String name) {
    port = null;
    return true;
  }
}

PendingMutationRecord _record(String id, int seq) => PendingMutationRecord(
      id: id,
      key: 'k',
      seq: seq,
      payload: {'op': id},
      queuedAt: DateTime(2026),
      optimisticSnapshot: {'name': id},
    );

Future<IsolatedHiveStore<String>> _openStore(String boxName) =>
    IsolatedHiveStore.open<String>(
      boxName: boxName,
      fromJson: (json) => json['v'] as String,
      toJson: (value) => {'v': value},
    );

/// What a background task does: take over all records, add one, close.
Future<List<String>> _backgroundPass(String path, SendPort port) =>
    Isolate.run(() async {
      await IsolatedHive.init(path, isolateNameServer: _Ports(port));
      final outbox = await IsolatedHiveMutationOutbox.open(boxName: 'shared');
      final store = await _openStore('shared_store');
      final seen = [for (final record in await outbox.loadAll()) record.id];
      for (final id in seen) {
        await outbox.delete(id);
      }
      await outbox.save(_record('background', 9));
      await store.writeWithTags(
        'k',
        Stored(
          value: 'background',
          meta: Metadata(version: 1, storedAt: DateTime(2026)),
        ),
        ['tag'],
      );
      await outbox.close();
      await store.close();
      return seen;
    });

void main() {
  late Directory directory;
  final ports = _Ports();
  var boxes = 0;

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('isolated_hive_');
    await IsolatedHive.init(directory.path, isolateNameServer: ports);
  });

  tearDownAll(() async {
    await IsolatedHive.close();
    await directory.delete(recursive: true);
  });

  testTaggableStoreConformance(
    'IsolatedHiveStore',
    () => _openStore('conformance_${++boxes}'),
  );

  test('two isolates share one outbox and one store', () async {
    final outbox = await IsolatedHiveMutationOutbox.open(boxName: 'shared');
    final store = await _openStore('shared_store');
    await outbox.save(_record('b', 2));
    await outbox.save(_record('a', 1));

    expect(await _backgroundPass(directory.path, ports.port!), ['a', 'b']);

    // The other isolate closed its side; this one keeps working.
    await outbox.save(_record('foreground', 10));
    final records = await outbox.loadAll();
    expect(records.map((r) => r.id), ['background', 'foreground']);
    expect(records.first.optimisticSnapshot, {'name': 'background'});
    expect((await store.read('k'))!.value, 'background');
    expect(await store.getKeysByTag('tag'), ['k']);
  });

  test('close waits for pending writes and rejects later ones', () async {
    final outbox = await IsolatedHiveMutationOutbox.open(boxName: 'closing');
    final save = outbox.save(_record('a', 1));
    await outbox.close();
    await save;
    expect(() => outbox.save(_record('b', 2)), throwsStateError);
    expect(outbox.isOpen, isFalse);
    final reopened = await IsolatedHiveMutationOutbox.open(boxName: 'closing');
    expect(await reopened.loadAll(), hasLength(1));
  });

  test('corrupted entries read as a miss and are removed', () async {
    final box =
        await IsolatedHive.openBox<Map<dynamic, dynamic>>('corrupt_store');
    await box.put('k', {'value': 'not a map'});
    final store = await _openStore('corrupt_store');
    expect(await store.read('k'), isNull);
    expect(await store.keys(), isEmpty);
  });

  test('corrupted records are skipped and reported', () async {
    final box =
        await IsolatedHive.openBox<Map<dynamic, dynamic>>('corrupt_outbox');
    await box.put('bad', {'id': 'bad'});
    final errors = <Object>[];
    final outbox = await IsolatedHiveMutationOutbox.open(
      boxName: 'corrupt_outbox',
      onError: errors.add,
    );
    await outbox.save(_record('good', 1));
    expect((await outbox.loadAll()).map((r) => r.id), ['good']);
    expect(errors, hasLength(1));
  });
}
