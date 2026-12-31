import 'package:syncache/syncache.dart';

/// Encodes [record] into the map shape stored in outbox boxes.
Map<String, Object?> encodeOutboxRecord(PendingMutationRecord record) => {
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
      if (record.invalidates != null) 'invalidates': record.invalidates,
      if (record.invalidateTags != null)
        'invalidateTags': record.invalidateTags,
    };

/// The composite `(seq, queuedAt, id)` order — the [MutationOutbox.loadAll]
/// contract, matching `MemoryMutationOutbox` in core. `seq` alone is not
/// enough: coalesced replacements and hand-restored records can share a
/// seq, and the tiebreak must be deterministic across backends.
int compareOutboxRecords(PendingMutationRecord a, PendingMutationRecord b) {
  final bySeq = a.seq.compareTo(b.seq);
  if (bySeq != 0) return bySeq;
  final byTime = a.queuedAt.compareTo(b.queuedAt);
  if (byTime != 0) return byTime;
  return a.id.compareTo(b.id);
}

/// Decodes a stored record; throws [FormatException] when it is malformed.
PendingMutationRecord decodeOutboxRecord(Map<dynamic, dynamic> raw) {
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
    invalidates: _decodeStrings(raw['invalidates'], 'invalidates', raw),
    invalidateTags: _decodeStrings(
      raw['invalidateTags'],
      'invalidateTags',
      raw,
    ),
  );
}

/// Decodes an optional list of strings; absent keys decode to null.
List<String>? _decodeStrings(
  Object? value,
  String field,
  Map<dynamic, dynamic> raw,
) {
  if (value == null) return null;
  if (value is! List || value.any((item) => item is! String)) {
    throw FormatException('Malformed $field', raw);
  }
  return value.cast<String>();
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
