import 'dart:async';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';

import 'outbox_codec.dart';

/// A `HiveMutationOutbox` alternative for outboxes that several isolates use,
/// such as an app and the background task that flushes its writes.
///
/// It goes through `IsolatedHive`, which gives all isolates one shared box;
/// see `IsolatedHiveStore` for why a plain box is not safe there and for the
/// required `IsolatedHive` initialization. The files are compatible with
/// `HiveMutationOutbox`, but never open the same box with both at once.
class IsolatedHiveMutationOutbox implements MutationOutbox {
  final IsolatedBox<Map<dynamic, dynamic>> _box;

  /// Invoked for each corrupted record skipped during [loadAll].
  final void Function(Object error)? onError;

  bool _isClosed = false;
  final Set<Future<void>> _pending = {};

  IsolatedHiveMutationOutbox._(this._box, this.onError);

  /// Opens the box named [boxName]. `IsolatedHive` must be initialized first.
  static Future<IsolatedHiveMutationOutbox> open({
    String boxName = 'syncache_outbox',
    void Function(Object error)? onError,
  }) async {
    final box = await IsolatedHive.openBox<Map<dynamic, dynamic>>(boxName);
    return IsolatedHiveMutationOutbox._(box, onError);
  }

  /// Whether this outbox has been closed.
  bool get isClosed => _isClosed;

  /// Whether this outbox is open and ready for operations.
  bool get isOpen => !_isClosed && _box.isOpen;

  /// Waits for pending writes, flushes them to disk, and detaches this
  /// outbox. The box itself stays open for the other isolates.
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    await Future.wait(_pending.toList());
    if (_box.isOpen) await _box.flush();
  }

  Future<void> _write(Future<void> Function() operation) {
    if (_isClosed) {
      throw StateError('IsolatedHiveMutationOutbox has been closed');
    }
    final result = operation();
    late final Future<void> tracked;
    tracked = result.then((_) {}, onError: (_) {}).whenComplete(() {
      _pending.remove(tracked);
    });
    _pending.add(tracked);
    return result;
  }

  @override
  Future<void> save(PendingMutationRecord record) =>
      _write(() => _box.put(record.id, encodeOutboxRecord(record)));

  @override
  Future<void> delete(String id) => _write(() => _box.delete(id));

  @override
  Future<void> clear() => _write(() => _box.clear());

  @override
  Future<List<PendingMutationRecord>> loadAll() async {
    if (_isClosed) {
      throw StateError('IsolatedHiveMutationOutbox has been closed');
    }
    final records = <PendingMutationRecord>[];
    for (final raw in (await _box.toMap()).values) {
      try {
        records.add(decodeOutboxRecord(raw));
      } catch (e) {
        onError?.call(e);
      }
    }
    return records..sort(compareOutboxRecords);
  }
}
