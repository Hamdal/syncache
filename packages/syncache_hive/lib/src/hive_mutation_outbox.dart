import 'dart:async';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';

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
      await _box.put(record.id, {
        'id': record.id,
        'key': record.key,
        'seq': record.seq,
        'payload': record.payload,
        'queuedAtMs': record.queuedAt.millisecondsSinceEpoch,
        // JSON-safe by contract; Hive preserves maps/lists/scalars as-is.
        if (record.optimisticSnapshot != null)
          'optimisticSnapshot': record.optimisticSnapshot,
        // 0.7.0 fields — nulls are written as absent keys so the shape of
        // pre-0.7.0-style records stays stable across save/decode.
        if (record.entityKey != null) 'entityKey': record.entityKey,
        if (record.mutationKind != null)
          'mutationKind': record.mutationKind!.name,
        if (record.operationId != null) 'operationId': record.operationId,
      });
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
          records.add(_decode(key, raw));
        } catch (e) {
          // Skip corrupted records instead of crashing; report when a
          // callback is installed.
          onError?.call(e);
        }
      }
      records.sort(_compositeOrder);
      return records;
    });
  }

  /// The composite `(seq, queuedAt, id)` order — the [MutationOutbox.loadAll]
  /// contract, matching `MemoryMutationOutbox` in core. `seq` alone is not
  /// enough: coalesced replacements and hand-restored records can share a
  /// seq, and the tiebreak must be deterministic across backends.
  static int _compositeOrder(PendingMutationRecord a, PendingMutationRecord b) {
    final bySeq = a.seq.compareTo(b.seq);
    if (bySeq != 0) return bySeq;
    final byTime = a.queuedAt.compareTo(b.queuedAt);
    if (byTime != 0) return byTime;
    return a.id.compareTo(b.id);
  }

  PendingMutationRecord _decode(dynamic boxKey, Map<dynamic, dynamic> raw) {
    final id = raw['id'];
    final key = raw['key'];
    final seq = raw['seq'];
    final queuedAtMs = raw['queuedAtMs'];
    if (id is! String || key is! String || seq is! int) {
      throw FormatException('Malformed outbox record', raw);
    }
    final entityKey = raw['entityKey'];
    final operationId = raw['operationId'];
    if (entityKey != null && entityKey is! String) {
      throw FormatException('Malformed entityKey', raw);
    }
    if (operationId != null && operationId is! String) {
      throw FormatException('Malformed operationId', raw);
    }
    final mutationKind = _decodeMutationKind(raw['mutationKind'], raw);
    // The pairing invariant from `PendingMutationRecord` holds on the
    // read path too: a record carrying only one half is malformed and
    // must route through the skip + onError corruption channel — letting
    // it decode would instead wedge the mutation forever, re-failing on
    // every recovery with no adapter-level signal.
    if ((entityKey != null) != (mutationKind != null)) {
      throw FormatException(
        'entityKey and mutationKind must be provided together '
        '(record carries ${entityKey != null ? 'only entityKey' : 'only mutationKind'})',
        raw,
      );
    }
    return PendingMutationRecord(
      id: id,
      key: key,
      seq: seq,
      payload: (raw['payload'] as Map?)?.cast<String, Object?>() ?? const {},
      queuedAt: queuedAtMs is int
          ? DateTime.fromMillisecondsSinceEpoch(queuedAtMs)
          : throw FormatException('Malformed queuedAtMs', raw),
      optimisticSnapshot: raw['optimisticSnapshot'],
      entityKey: entityKey as String?,
      mutationKind: mutationKind,
      operationId: operationId as String?,
    );
  }

  /// Decodes the stringified [MutationKind], treating an unknown value as
  /// corruption — never silently dropping coalescing metadata. Absent keys
  /// (records written by 0.6.0) decode to null.
  MutationKind? _decodeMutationKind(Object? name, Map<dynamic, dynamic> raw) {
    if (name == null) return null;
    if (name is! String) {
      throw FormatException('Malformed mutationKind', raw);
    }
    final kind = MutationKind.values.asNameMap()[name];
    if (kind == null) {
      throw FormatException('Unknown mutationKind: $name', raw);
    }
    return kind;
  }
}
