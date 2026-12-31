/// The intent kind of a mutation under keyed coalescing.
///
/// Supplied at `mutate(mutationKind: ...)` together with `entityKey`, and
/// persisted on [PendingMutationRecord.mutationKind] so replayed records
/// coalesce under the same rules as fresh ones.
enum MutationKind {
  /// PUT-shaped create-or-update. Idempotent, and the only kind that may
  /// be the survivor of a coalescing collapse (an `upsert` replaces a
  /// pending `upsert` or `delete` under the same entity key).
  ///
  /// Fits version/etag/`updated_at`-preconditioned upsert endpoints.
  /// POST-create flows (a create the server must see as a create) must not
  /// use keyed coalescing.
  upsert,

  /// DELETE-shaped intent. A `delete` replaces a pending `upsert` under
  /// the same entity key (tombstone wins); a pending `delete` is never
  /// replaced by an `upsert` — that mutation queues behind it instead, so
  /// a delete-then-re-create replays as two operations in order.
  delete,
}

/// A persisted, serializable description of a pending mutation.
///
/// [Mutation] contains closures (`apply`, `send`) and cannot be serialized.
/// The outbox therefore persists a *record* — an opaque, JSON-safe [payload]
/// the caller supplies to [Syncache.mutate] — and the app maps records back
/// to live `Mutation` objects on recovery via the resolver passed to
/// [Syncache.recoverPendingMutations].
class PendingMutationRecord {
  /// Stable mutation id, matching [PendingMutationInfo.id] from the queue.
  final String id;

  /// The cache key this mutation affects.
  final String key;

  /// Monotonic enqueue order. Records with lower [seq] were enqueued first
  /// and must be replayed first.
  final int seq;

  /// Caller-supplied, JSON-safe description of the change to make.
  ///
  /// Syncache never interprets the payload; the recovery resolver reads it
  /// to rebuild the live `Mutation` (e.g. switching on an `'op'` field).
  final Map<String, Object?> payload;

  /// Caller-supplied, JSON-safe snapshot of the optimistic value at enqueue
  /// time (the value [Syncache.mutate] applied to the cache).
  ///
  /// When provided (and a `decodeOptimisticSnapshot` codec is configured on
  /// the cache), recovery replays the *exact* pre-death value instead of
  /// re-deriving it via `apply(currentCached)` — which would double-apply
  /// when the cache retained the optimistic state. Null means the caller
  /// opted out and recovery falls back to re-derivation.
  final Object? optimisticSnapshot;

  /// When the mutation was originally enqueued.
  final DateTime queuedAt;

  /// The entity this mutation targets under keyed coalescing, when the
  /// mutation was enqueued with `mutate(entityKey: ...)`. Null otherwise.
  ///
  /// Grouping by [entityKey] is what allows a newer intent to replace an
  /// older pending one (see `MutationKind` for the per-kind rules); the
  /// cache [key] remains the grouping for optimistic rebasing and the two
  /// axes are independent.
  final String? entityKey;

  /// The coalescing intent for [entityKey]. Non-null exactly when
  /// [entityKey] is non-null.
  final MutationKind? mutationKind;

  /// Stable idempotency key for this mutation: auto-generated when the
  /// mutation was enqueued without `mutate(operationId: ...)`, persisted,
  /// and therefore identical across retries and crash-replay.
  ///
  /// Null only for records persisted by versions before 0.7.0. Exposed to
  /// the send implementation via `MutationSendContext.operationId` — apps
  /// forward it to the server (e.g. `Idempotency-Key` header) to make
  /// replays and retries dedupe server-side.
  final String? operationId;

  /// Cache keys or glob patterns to invalidate once the server confirms the
  /// mutation, as passed to `mutate(invalidates: ...)`. Keys of a scoped
  /// cache are stored with their scope prefix.
  ///
  /// Null when there are none, and for records persisted before these fields
  /// existed.
  final List<String>? invalidates;

  /// Tags to invalidate once the server confirms the mutation, as passed to
  /// `mutate(invalidateTags: ...)`. Null under the same conditions as
  /// [invalidates].
  final List<String>? invalidateTags;

  /// Creates a pending mutation record.
  ///
  /// The new (0.7.0) parameters are optional so decoders written before
  /// 0.7.0 keep compiling, and [operationId] is deliberately **not**
  /// defaulted here: a pre-0.7.0 record decoded from storage must stay
  /// null (a freshly generated id would differ on every `loadAll`), and a
  /// post-0.7.0 record's id was already generated once at enqueue time and
  /// must be preserved byte-for-byte on decode. Generation lives in the
  /// mutation queue, which is the only writer of fresh records.
  /// [entityKey] and [mutationKind] must be provided together — the queue
  /// enforces this at `mutate` time, and hand-rolled outbox decoders
  /// should treat a record carrying only one of them as malformed.
  const PendingMutationRecord({
    required this.id,
    required this.key,
    required this.seq,
    required this.payload,
    required this.queuedAt,
    this.optimisticSnapshot,
    this.entityKey,
    this.mutationKind,
    this.operationId,
    this.invalidates,
    this.invalidateTags,
  });

  @override
  String toString() => 'PendingMutationRecord(id: $id, key: $key, seq: $seq)';
}
