import 'dart:async';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';

import 'outbox_codec.dart';

/// A Hive-backed [MutationOutbox] for durable offline writes.
///
/// Records live in their **own box** (default name `syncache_outbox`), never
/// in the user's cache box: clearing the cache must not destroy unsynced
/// writes. The box can be opened alongside any [HiveStore] (or any other
/// cache backend) — the outbox backend is independent of the cache backend.
///
/// Built on `hive_ce`; the serialized shape is plain JSON maps keyed by
/// mutation id, with `seq` and `queuedAt` embedded so recovery replays in
/// enqueue order.
///
/// ## Example
///
/// ```dart
/// final outbox = await HiveMutationOutbox.open();
/// final cache = Syncache<User>(store: store, outbox: outbox);
/// // ... later, at startup:
/// await cache.recoverPendingMutations(resolve);
/// // ... when shutting down:
/// await outbox.close();
/// ```
///
/// A corrupted record (e.g. written by a different schema version) is
/// skipped and reported through [onError] — it never crashes [loadAll].
///
/// When a background isolate uses the same box, use
/// `IsolatedHiveMutationOutbox` in both places instead.
///
/// ## Schema evolution
///
/// Since 0.7.0, records also carry the keyed-coalescing and replay-safety
/// fields (`entityKey`, `mutationKind`, `operationId`), written as absent
/// keys when null. Boxes written by 0.6.0 open as-is: absent keys decode
/// back to null, so old records keep replaying unchanged. A record whose
/// `mutationKind` value is not a known kind is treated as corrupted
/// (skipped + reported via [onError]) rather than silently dropping
/// coalescing metadata.
class HiveMutationOutbox implements MutationOutbox {
  final Box<Map<dynamic, dynamic>> _box;
  final void Function(Object error)? onError;

  bool _isClosed = false;
  int _pendingOperations = 0;
  Completer<void>? _pendingCompleter;

  /// Use [open] to create a [HiveMutationOutbox] with a managed box.
  HiveMutationOutbox({
    required Box<Map<dynamic, dynamic>> box,
    this.onError,
  }) : _box = box;

  /// Opens a [HiveMutationOutbox] with the specified box name.
  ///
  /// **Important:** Hive must be initialized before calling this method.
  /// Call `Hive.init(path)` — or `Hive.initFlutter()` from `hive_ce_flutter`
  /// in your app — first.
  ///
  /// [onError] is invoked for each corrupted record skipped during
  /// [loadAll].
  static Future<HiveMutationOutbox> open({
    String boxName = 'syncache_outbox',
    void Function(Object error)? onError,
  }) async {
    final box = await Hive.openBox<Map<dynamic, dynamic>>(boxName);
    return HiveMutationOutbox(box: box, onError: onError);
  }

  /// Whether this outbox has been closed.
  ///
  /// After closing, all operations throw [StateError].
  bool get isClosed => _isClosed;

  /// Whether this outbox is open and ready for operations.
  bool get isOpen => !_isClosed && _box.isOpen;

  /// Checks that the outbox is not closed and throws [StateError] if it is.
  void _checkNotClosed() {
    if (_isClosed) {
      throw StateError('HiveMutationOutbox has been closed');
    }
    if (!_box.isOpen) {
      throw StateError('HiveMutationOutbox box is not open');
    }
  }

  /// Executes an async operation with safe close handling, mirroring
  /// [HiveStore]: close() waits for in-flight operations to finish.
  Future<R> _withOperation<R>(Future<R> Function() operation) async {
    _checkNotClosed();
    _pendingOperations++;
    try {
      return await operation();
    } finally {
      _pendingOperations--;
      if (_pendingOperations == 0 && _pendingCompleter != null) {
        _pendingCompleter!.complete();
        _pendingCompleter = null;
      }
    }
  }

  /// Closes the outbox box, waiting for pending operations to complete.
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    if (_pendingOperations > 0) {
      _pendingCompleter ??= Completer<void>();
      await _pendingCompleter!.future;
    }
    await _box.close();
  }

  @override
  Future<void> save(PendingMutationRecord record) {
    return _withOperation(() async {
      await _box.put(record.id, encodeOutboxRecord(record));
    });
  }

  @override
  Future<void> delete(String id) {
    return _withOperation(() => _box.delete(id));
  }

  @override
  Future<void> clear() {
    return _withOperation(() => _box.clear());
  }

  @override
  Future<List<PendingMutationRecord>> loadAll() {
    return _withOperation(() async {
      final records = <PendingMutationRecord>[];
      for (final key in _box.keys) {
        final raw = _box.get(key);
        if (raw == null) continue;
        try {
          records.add(decodeOutboxRecord(raw));
        } catch (e) {
          // Skip corrupted records instead of crashing; report when a
          // callback is installed.
          onError?.call(e);
        }
      }
      records.sort(compareOutboxRecords);
      return records;
    });
  }
}
