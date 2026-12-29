import 'dart:async';

import 'conflict_resolver.dart';
import 'exceptions.dart';
import 'metadata.dart';
import 'mutation.dart';
import 'mutation_handle.dart';
import 'mutation_outbox.dart';
import 'mutation_verdict.dart';
import 'network.dart';
import 'observer.dart';
import 'operation_id.dart';
import 'pending_mutation_info.dart';
import 'pending_mutation_record.dart';
import 'retry.dart';
import 'store.dart';
import 'stored.dart';

int _mutationIdCounter = 0;

class PendingMutation<T> {
  final String id;
  final String key;
  final Mutation<T> mutation;

  /// Caller-supplied, JSON-safe description of the change, persisted in the
  /// outbox (when configured) and handed back to the recovery resolver.
  final Map<String, Object?>? payload;

  /// Caller-supplied, JSON-safe snapshot of the optimistic value at enqueue
  /// time. Persisted in the outbox (when configured) and used by recovery
  /// to replay the exact value instead of re-deriving it.
  final Object? optimisticSnapshot;

  /// The coalescing axis (backend entity) under keyed coalescing. Non-null
  /// exactly when [mutationKind] is non-null. Persisted on the record so
  /// replayed mutations coalesce with fresh ones under the same rules.
  final String? entityKey;

  /// The coalescing intent for [entityKey] — see [MutationKind].
  final MutationKind? mutationKind;

  /// Stable idempotency key for the persisted record
  /// ([PendingMutationRecord.operationId]): generated here when the app
  /// did not supply one, so repeated `toRecord()` calls and crash-replays
  /// see one stable value.
  final String? operationId;

  /// Honest per-process send counter — handed to the send context as
  /// `attempt` and advanced on **every** send, whether the retry was
  /// budget-driven (`retryIf`/`maxAttempts`) or server-advised (a `Retry`
  /// verdict, which does not consume the budget). Not persisted; resets on
  /// recovery.
  int sendAttempts = 0;

  /// Mutable because it's updated when earlier mutations complete and the
  /// base value changes. Subsequent pending mutations for the same key have
  /// their `apply` functions re-applied on top of the new server value.
  T optimisticValue;

  /// Monotonic enqueue order, assigned by [MutationQueue.add]. Replayed
  /// mutations keep the seq of their persisted record.
  int seq;

  int retryCount;
  final DateTime queuedAt;
  DateTime? lastAttemptAt;
  Object? lastError;
  PendingMutationStatus status;

  /// Per-call conflict resolution override (from `mutate(conflictResolver:)`).
  /// Takes precedence over the cache-wide default on
  /// [MutationQueue.conflictResolver]. Null when neither was configured.
  final ConflictResolver<T>? conflictResolver;

  /// Whether this mutation was explicitly discarded from the queue
  /// ([MutationQueue.clear], [MutationQueue.removeById], retry exhaustion).
  ///
  /// Used by the outbox save path: a record whose save completes after its
  /// mutation was discarded must be deleted again. [MutationQueue.dispose]
  /// deliberately does NOT set this — records must survive dispose so a
  /// fresh [Syncache] can replay them.
  bool discarded = false;
  final List<String>? invalidates;
  final List<String>? invalidateTags;

  final Completer<MutationOutcome<T>> _outcomeCompleter =
      Completer<MutationOutcome<T>>();

  PendingMutation({
    required this.key,
    required this.mutation,
    required this.optimisticValue,
    this.retryCount = 0,
    this.invalidates,
    this.invalidateTags,
    this.payload,
    this.optimisticSnapshot,
    this.conflictResolver,
    this.entityKey,
    this.mutationKind,
    String? operationId,
    this.seq = 0,
    String? id,
  })  : operationId = operationId ?? generateOperationId(),
        id = id ?? 'mut_${++_mutationIdCounter}',
        queuedAt = DateTime.now(),
        status = PendingMutationStatus.pending {
    // Loud in ALL modes (not an assert): a decoded outbox record carrying
    // only one of the pair is malformed — recover() reports it via
    // onOutboxReplayFailed and leaves the record in the outbox.
    if ((entityKey == null) != (mutationKind == null)) {
      throw StateError(
        'PendingMutation: entityKey and mutationKind must be provided '
        'together.',
      );
    }
    // Replayed mutations keep their original (possibly from a previous
    // process) id; seed the counter past it so freshly generated ids can
    // never collide with a still-pending replayed one.
    final match = RegExp(r'^mut_(\d+)$').firstMatch(this.id);
    final n = match == null ? null : int.parse(match.group(1)!);
    if (n != null && n > _mutationIdCounter) _mutationIdCounter = n;
  }

  /// The handle callers receive from `Syncache.mutate`.
  MutationHandle<T> get handle =>
      MutationHandle<T>.fromCompleter(_outcomeCompleter);

  /// Settles the handle exactly once; later settlement attempts are
  /// ignored (e.g. a removed in-flight mutation whose send still succeeds).
  void settle(MutationOutcome<T> outcome) {
    if (!_outcomeCompleter.isCompleted) {
      _outcomeCompleter.complete(outcome);
    }
  }

  PendingMutationInfo toInfo() {
    return PendingMutationInfo(
      id: id,
      key: key,
      retryCount: retryCount,
      queuedAt: queuedAt,
      lastAttemptAt: lastAttemptAt,
      lastError: lastError,
      status: status,
      payload: payload,
    );
  }

  /// The outbox record describing this mutation for persistence.
  PendingMutationRecord toRecord() {
    return PendingMutationRecord(
      id: id,
      key: key,
      seq: seq,
      payload: payload ?? const {},
      queuedAt: queuedAt,
      optimisticSnapshot: optimisticSnapshot,
      entityKey: entityKey,
      mutationKind: mutationKind,
      operationId: operationId,
    );
  }
}

typedef InvalidationCallback = Future<void> Function(
    List<String>? patterns, List<String>? tags);

typedef NotifyCallback = Future<void> Function(String key);

/// Manages the queue of pending mutations and their sync processing.
class MutationQueue<T> {
  final Store<T> store;
  final Network network;
  final MutationRetryConfig retryConfig;
  final MutationOutbox? outbox;

  /// Cache-wide default for conflict resolution. Consulted when a
  /// mutation's send throws [SyncacheConflictException] and the mutation
  /// has no per-call [PendingMutation.conflictResolver]. Null when the
  /// cache was constructed without one — conflicts then fail terminally
  /// instead of being retried.
  final ConflictResolver<T>? conflictResolver;

  /// Decodes a persisted [PendingMutationRecord.optimisticSnapshot] back
  /// into a `T`. Null when the cache has no codec configured.
  final T Function(Object? snapshot)? decodeOptimisticSnapshot;

  final void Function(void Function(SyncacheObserver observer)) notifyObservers;
  final NotifyCallback notifyWatchers;
  final InvalidationCallback performInvalidations;

  final List<PendingMutation<T>> _pendingMutations = [];
  bool _isProcessingQueue = false;
  int _seqCounter = 0;
  StreamController<List<PendingMutationInfo>>? _pendingMutationsController;
  StreamController<bool>? _isSyncedController;
  MutationQueue({
    required this.store,
    required this.network,
    required this.retryConfig,
    required this.notifyObservers,
    required this.notifyWatchers,
    required this.performInvalidations,
    this.outbox,
    this.decodeOptimisticSnapshot,
    this.conflictResolver,
  });

  int get count => _pendingMutations.length;
  bool get hasPending => _pendingMutations.isNotEmpty;

  List<PendingMutationInfo> get snapshot =>
      _pendingMutations.map((m) => m.toInfo()).toList();

  /// Emits a new list whenever the pending mutations change.
  ///
  /// Seeded: every new listener first receives the current pending list,
  /// then live updates — late subscribers never miss the current state.
  Stream<List<PendingMutationInfo>> get stream {
    _pendingMutationsController ??=
        StreamController<List<PendingMutationInfo>>.broadcast();
    final controller = _pendingMutationsController!;
    return Stream<List<PendingMutationInfo>>.multi((listener) {
      listener.add(snapshot);
      final subscription = controller.stream.listen(
        listener.add,
        onError: listener.addError,
        onDone: listener.close,
      );
      listener.onCancel = subscription.cancel;
    });
  }

  /// Emits `true` when all mutations are synced, `false` otherwise.
  ///
  /// Seeded: every new listener first receives the current sync state
  /// (`false` while mutations are pending, `true` when the queue is empty),
  /// then live updates.
  Stream<bool> get isSyncedStream {
    _isSyncedController ??= StreamController<bool>.broadcast();
    final controller = _isSyncedController!;
    return Stream<bool>.multi((listener) {
      listener.add(_pendingMutations.isEmpty);
      final subscription = controller.stream.listen(
        listener.add,
        onError: listener.addError,
        onDone: listener.close,
      );
      listener.onCancel = subscription.cancel;
    });
  }

  /// Enqueues [mutation] and, when an outbox is configured, persists its
  /// record before the returned future completes — so a crash after
  /// `mutate()` resolves can never lose the write. The processing pass
  /// starts once the save has landed. Failures are reported via
  /// `onOutboxError` and never propagate.
  ///
  /// Keyed coalescing: when [mutation] carries an `entityKey` and a
  /// superseding pending mutation exists for the same entity (per the
  /// `MutationKind` precedence rules), it replaces that mutation — newest
  /// intent wins, FIFO order relative to other entities preserved.
  Future<void> add(PendingMutation<T> mutation) {
    final victim = _findCoalescingVictim(mutation);
    if (victim != null) {
      _supersede(victim, mutation);
    } else {
      _pendingMutations.add(mutation);
      if (outbox != null) mutation.seq = ++_seqCounter;
      _notifyChanged();
    }
    if (outbox == null) {
      processQueue();
      return Future.value();
    }
    if (victim == null) {
      return _saveToOutbox(mutation).then((_) => processQueue());
    }
    // crash-safe (save-survivor-first) order: the survivor's record lands BEFORE the
    // superseded record is deleted. A crash between the two leaves both on
    // disk; the composite `(seq, queuedAt, id)` replay order converges on
    // the survivor. The reverse order would lose the newest intent.
    return _saveToOutbox(mutation).then((_) {
      return _deleteFromOutbox(victim.id);
    }).then((_) => processQueue());
  }

  /// Finds the pending mutation [mutation] supersedes, if any: the
  /// last-enqueued non-in-flight mutation with the same `entityKey` whose
  /// kind allows replacement per the precedence table
  /// (`upsert` replaces `upsert`; `delete` replaces `upsert` or `delete`;
  /// an `upsert` never replaces a pending `delete` — that mutation appends
  /// instead, so the server sees delete-then-create).
  ///
  /// In-flight (`syncing`) mutations are exempt: an HTTP request cannot be
  /// retracted, so the incoming mutation queues behind it and the existing
  /// same-cache-key rebasing chains the values. A `retrying` mutation
  /// (sleeping out backoff) *is* replaceable — coalescing cancels a doomed
  /// retry.
  PendingMutation<T>? _findCoalescingVictim(PendingMutation<T> mutation) {
    if (mutation.entityKey == null) return null;
    PendingMutation<T>? victim;
    for (final candidate in _pendingMutations) {
      if (candidate.entityKey != mutation.entityKey) continue;
      if (candidate.status == PendingMutationStatus.syncing) continue;
      if (!_supersedes(mutation.mutationKind!, candidate.mutationKind!)) {
        continue;
      }
      // Keep the last match in list order — list order equals the
      // composite outbox order, so after a crash-window recovery (two
      // records, same entity key) the survivor replaces the newest one and
      // the stale sibling replays first, converging on the survivor.
      victim = candidate;
    }
    return victim;
  }

  /// Whether an incoming mutation of kind [incoming] replaces a pending
  /// mutation of kind [pendingKind]. Returns false only for the one
  /// append cell of the table: `upsert` after a pending `delete`.
  static bool _supersedes(MutationKind incoming, MutationKind pendingKind) {
    switch (incoming) {
      case MutationKind.delete:
        return true; // tombstone wins over upsert or delete
      case MutationKind.upsert:
        return pendingKind == MutationKind.upsert;
    }
  }

  /// Replaces [victim] with [survivor] in the queue: same list index (the
  /// `list order == seq order` invariant the processing loop depends on)
  /// and same `seq` slot (coalescing never reorders the entity's write
  /// relative to other entities).
  ///
  /// No store write: the survivor's optimistic value was computed at its
  /// own enqueue, chained on top of the victim's applied write, so the
  /// cache already reflects the newest intent. The victim's handle settles
  /// [MutationSuperseded] and any in-flight save of its record
  /// self-corrects via the `discarded` flag.
  void _supersede(PendingMutation<T> victim, PendingMutation<T> survivor) {
    final index = _pendingMutations.indexOf(victim);
    _pendingMutations[index] = survivor;
    survivor.seq = victim.seq;
    victim.discarded = true;
    notifyObservers((o) => o.onMutationSuperseded(victim.key, survivor.id));
    victim.settle(MutationSuperseded<T>(survivor.id));
    _notifyChanged();
  }

  /// Persists [mutation] to the outbox. Failures are reported via
  /// `onOutboxError` and never block the in-memory queue.
  Future<void> _saveToOutbox(PendingMutation<T> mutation) async {
    try {
      await outbox!.save(mutation.toRecord());
      // The mutation may have been discarded while the save was in flight;
      // drop the freshly written record so the outbox mirrors the queue.
      // Dispose does not count as discarding: its records survive so a
      // restart can replay them.
      if (mutation.discarded) {
        await _deleteFromOutbox(mutation.id);
      }
    } catch (e) {
      notifyObservers((o) => o.onOutboxError(e));
    }
  }

  /// Removes [id]'s record from the outbox. Failures are reported via
  /// `onOutboxError`; a lingering record is replayed on the next recovery,
  /// which is why endpoints should be idempotent.
  Future<void> _deleteFromOutbox(String id) async {
    try {
      await outbox!.delete(id);
    } catch (e) {
      notifyObservers((o) => o.onOutboxError(e));
    }
  }

  /// Clears pending mutations. The currently syncing mutation (if any)
  /// will complete, but no further mutations will be processed after it.
  ///
  /// Every removed mutation's [MutationHandle] is settled with
  /// [MutationDiscarded].
  void clear() {
    final List<PendingMutation<T>> removed;
    // Keep only the in-flight mutation to avoid corrupting the processing loop
    if (_isProcessingQueue && _pendingMutations.isNotEmpty) {
      final current = _pendingMutations.first;
      removed = _pendingMutations.sublist(1);
      _pendingMutations.clear();
      _pendingMutations.add(current);
    } else {
      removed = _pendingMutations.toList();
      _pendingMutations.clear();
    }
    for (final mutation in removed) {
      mutation.discarded = true;
      mutation.settle(MutationDiscarded<T>());
      if (outbox != null) {
        unawaited(_deleteFromOutbox(mutation.id));
      }
    }
    _notifyChanged();
  }

  /// Returns `true` if a mutation was removed, `false` if empty.
  ///
  /// Deprecated: use [removeById] to remove a specific mutation.
  @Deprecated('Use removeById to remove a specific mutation')
  bool removeFirst() {
    if (_pendingMutations.isEmpty) return false;
    final removed = _pendingMutations.removeAt(0);
    removed.discarded = true;
    removed.settle(MutationDiscarded<T>());
    if (outbox != null) {
      unawaited(_deleteFromOutbox(removed.id));
    }
    _notifyChanged();
    return true;
  }

  /// Removes the pending mutation with the given [id] from the queue and
  /// settles its handle with [MutationDiscarded].
  ///
  /// Returns `true` if a mutation with that id was found and removed.
  /// If the removed mutation was currently syncing, its request may still
  /// reach the server; Syncache simply stops tracking it.
  bool removeById(String id) {
    final index = _pendingMutations.indexWhere((m) => m.id == id);
    if (index < 0) return false;
    final removed = _pendingMutations.removeAt(index);
    removed.discarded = true;
    removed.settle(MutationDiscarded<T>());
    if (outbox != null) {
      unawaited(_deleteFromOutbox(removed.id));
    }
    _notifyChanged();
    return true;
  }

  /// Discards every pending mutation whose cache key lives in [scope]
  /// (keys prefixed `'$scope:'`) and deletes their outbox records.
  ///
  /// Returns the number of discarded mutations **after the outbox deletes
  /// have landed** — the await is the point: the account-switch recipe
  /// calls this before the next session's `recover`, and returning early
  /// would let recovery's `loadAll` race the deletes and re-enqueue the
  /// signed-out account's records.
  ///
  /// In-flight (`syncing`) mutations are exempt: an HTTP request cannot be
  /// retracted, so they settle on their own and their records are deleted
  /// then. If an outbox delete fails, the record remains and is reported
  /// via `SyncacheObserver.onOutboxError` (outbox failures never block
  /// cache operations).
  Future<int> clearScopeMutations(String scope) async {
    final prefix = '$scope:';
    final removed = <PendingMutation<T>>[];
    _pendingMutations.removeWhere((m) {
      if (m.key.startsWith(prefix) &&
          m.status != PendingMutationStatus.syncing) {
        removed.add(m);
        return true;
      }
      return false;
    });
    for (final m in removed) {
      m.discarded = true;
      m.settle(MutationDiscarded<T>());
    }
    if (removed.isNotEmpty) _notifyChanged();
    if (outbox != null) {
      for (final m in removed) {
        await _deleteFromOutbox(m.id);
      }
    }
    return removed.length;
  }

  /// Re-enqueues persisted outbox records as live pending mutations.
  ///
  /// Loads all records ordered by seq and, for each one the [resolve]
  /// callback successfully maps back to a [Mutation], appends it to the
  /// queue **without re-applying or re-writing** the optimistic update —
  /// the optimistic value was already written to the store before the
  /// process died.
  ///
  /// The value handed to `send` comes from the record's
  /// [PendingMutationRecord.optimisticSnapshot] decoded via the cache's
  /// `decodeOptimisticSnapshot` codec, so replay delivers the exact
  /// pre-death value. Records stored without a snapshot fall back to
  /// re-deriving `apply(currentCached)` — see [Syncache.mutate] for why
  /// providing a snapshot matters.
  ///
  /// Records whose resolver throws — or whose cache entry is gone — are
  /// reported via `onOutboxReplayFailed` and left in the outbox; they are
  /// never dropped silently.
  ///
  /// After recovery the queue is flushed immediately if the network is
  /// online. Records stay in the outbox until each send succeeds, so a
  /// crash mid-replay is safe to recover from again.
  ///
  /// Returns the number of mutations re-enqueued. Returns 0 when no outbox
  /// is configured. Intended to be called once at startup, before
  /// [Syncache.recoverPendingMutations] hands control back to the app.
  Future<int> recover(
    Future<Mutation<T>> Function(PendingMutationRecord record) resolve,
  ) async {
    final outbox = this.outbox;
    if (outbox == null) return 0;

    final records = await outbox.loadAll();
    var reEnqueued = 0;
    for (final record in records) {
      try {
        final cached = await store.read(record.key);
        if (cached == null) {
          throw StateError(
            'No cache entry for key "${record.key}"; '
            'cannot re-derive the value to send.',
          );
        }
        final mutation = await resolve(record);
        final T optimisticValue;
        if (record.optimisticSnapshot != null) {
          final decode = decodeOptimisticSnapshot;
          if (decode == null) {
            throw StateError(
              'Record ${record.id} carries an optimisticSnapshot but the '
              'Syncache was constructed without decodeOptimisticSnapshot. '
              'Configure the codec — otherwise replay would fall back to '
              're-derivation and could double-apply.',
            );
          }
          // Exact pre-death optimistic value: no re-derivation.
          optimisticValue = decode(record.optimisticSnapshot);
        } else {
          // Documented fallback (no snapshot stored): re-derive the value
          // from the current cached state. Note this can double-apply when
          // the cache retained the optimistic write — prefer snapshots.
          optimisticValue = mutation.apply(cached.value);
        }
        // Seed the seq counter past replayed records so mutations enqueued
        // later in this process order after them.
        if (record.seq > _seqCounter) _seqCounter = record.seq;
        _pendingMutations.add(PendingMutation<T>(
          key: record.key,
          mutation: mutation,
          optimisticValue: optimisticValue,
          payload: record.payload,
          optimisticSnapshot: record.optimisticSnapshot,
          entityKey: record.entityKey,
          mutationKind: record.mutationKind,
          operationId: record.operationId,
          seq: record.seq,
          id: record.id,
        ));
        reEnqueued++;
        _notifyChanged();
      } catch (e) {
        notifyObservers((o) => o.onOutboxReplayFailed(record, e));
      }
    }
    if (reEnqueued > 0) {
      unawaited(processQueue());
    }
    return reEnqueued;
  }

  void dispose() {
    // Settle every outstanding handle (including an in-flight mutation's)
    // so callers awaiting MutationHandle.outcome are never left hanging.
    for (final mutation in _pendingMutations) {
      mutation.settle(MutationDiscarded<T>());
    }
    _pendingMutations.clear();
    // Deliberately NOT clearing the outbox here: preserving records across
    // dispose/recreate is what lets a fresh Syncache replay unsynced
    // writes after a process restart (see [recover]).
    _isProcessingQueue = false;
    _pendingMutationsController?.close();
    _pendingMutationsController = null;
    _isSyncedController?.close();
    _isSyncedController = null;
  }

  void _notifyChanged() {
    if (_pendingMutationsController != null &&
        !_pendingMutationsController!.isClosed) {
      _pendingMutationsController!.add(snapshot);
    }
    if (_isSyncedController != null && !_isSyncedController!.isClosed) {
      _isSyncedController!.add(_pendingMutations.isEmpty);
    }
  }

  /// Processes the pending mutation queue now.
  ///
  /// Idempotent: if a processing pass is already running (or the network
  /// is offline) this returns immediately and the existing pass keeps
  /// running. Used by [Syncache.processPendingMutations] and by the
  /// automatic reconnect flush for [ReactiveNetwork] networks.
  Future<void> processQueue() async {
    if (_isProcessingQueue || !network.isOnline) return;
    _isProcessingQueue = true;

    while (_pendingMutations.isNotEmpty && network.isOnline) {
      final pending = _pendingMutations.first;

      pending.status = PendingMutationStatus.syncing;
      pending.lastAttemptAt = DateTime.now();
      _notifyChanged();

      try {
        // The honest attempt counter advances on every send, budget- or
        // verdict-driven; it feeds the context and (for server-advised
        // retries) the backoff curve.
        final ctx = MutationSendContext<T>(
          value: pending.optimisticValue,
          operationId: pending.operationId,
          entityKey: pending.entityKey,
          mutationKind: pending.mutationKind,
          attempt: pending.sendAttempts,
        );
        pending.sendAttempts++;
        final verdict = await pending.mutation.send(ctx);

        var rescheduleOffline = false;
        switch (verdict) {
          case Applied<T>(:final value):
            await _settleConfirmed(
              pending,
              value,
              MutationSuccess(value),
              (key) => notifyObservers((o) => o.onMutationSuccess(key)),
            );
          case Rejected<T>(:final reason):
            // Deterministic rejection (4xx-class): settle once, never
            // retry, no budget burn. See _rejectPending.
            _rejectPending(pending, reason);
          case Retry<T>(:final after):
            // Server-advised pacing: does NOT consume the retry budget
            // (no retryCount++) and fires no onMutationRetry — that event
            // reports errors, and pacing is not an error. The backoff is
            // keyed on the honest attempt counter so a stream of `Retry()`
            // verdicts backs off instead of spinning at the floor delay.
            pending.status = PendingMutationStatus.retrying;
            _notifyChanged();

            final delay = after ?? retryConfig.delay(pending.sendAttempts - 1);
            await Future<void>.delayed(delay);
            if (!network.isOnline) rescheduleOffline = true;
        }

        if (rescheduleOffline) {
          // Leave the mutation queued; the while-condition below stops the
          // pass offline. It is re-attempted on the next flush (reconnect
          // or manual).
          pending.status = PendingMutationStatus.pending;
          _notifyChanged();
          break;
        }
      } catch (e, st) {
        pending.lastError = e;

        // A conflict is the server's verdict on a stale write, not a
        // transient failure: retrying the same send would just conflict
        // again. Resolve it (or fail terminally) — never plain-retry.
        if (e is SyncacheConflictException<T>) {
          await _handleConflict(pending, e, st);
          continue;
        }

        notifyObservers((o) => o.onMutationError(pending.key, e, st));

        final shouldRetry = retryConfig.shouldRetry(e) &&
            pending.retryCount < retryConfig.maxAttempts;

        if (!shouldRetry) {
          _removeAndFail(pending, e, st);
          continue;
        }

        pending.status = PendingMutationStatus.retrying;
        _notifyChanged();

        final delay = retryConfig.delay(pending.retryCount);
        notifyObservers((o) =>
            o.onMutationRetry(pending.key, pending.retryCount, e, delay));

        pending.retryCount++;
        await Future<void>.delayed(delay);

        if (!network.isOnline) {
          pending.status = PendingMutationStatus.pending;
          _notifyChanged();
          break;
        }
      }
    }

    _isProcessingQueue = false;
  }

  /// Writes the server-confirmed state for [pending] and settles its
  /// handle. Mutations enqueued behind it for the same key are re-applied
  /// on top of [confirmedValue] (their optimistic values updated too), the
  /// composite value is stored, and watchers plus the mutation's
  /// invalidations run. Finally the mutation is removed from the queue and
  /// its outbox record deleted.
  ///
  /// [outcome] is the terminal handle settlement ([MutationSuccess] or
  /// [MutationResolved]); [onConfirmed] fires the matching observer event
  /// ([SyncacheObserver.onMutationSuccess] /
  /// [SyncacheObserver.onMutationResolved]) after the store write and
  /// before watchers are notified.
  Future<void> _settleConfirmed(
    PendingMutation<T> pending,
    T confirmedValue,
    MutationOutcome<T> outcome,
    void Function(String key) onConfirmed,
  ) async {
    var currentValue = confirmedValue;

    // Re-apply pending mutations for the same key to preserve optimistic
    // updates from mutations that were added while this one was in flight.
    final pendingSnapshot = _pendingMutations.toList();
    for (final pendingMutation in pendingSnapshot) {
      if (pendingMutation.key == pending.key && pendingMutation != pending) {
        currentValue = pendingMutation.mutation.apply(currentValue);
        pendingMutation.optimisticValue = currentValue;
      }
    }

    final cached = await store.read(pending.key);
    final meta = Metadata(
      version: (cached?.meta.version ?? 0) + 1,
      storedAt: DateTime.now(),
      ttl: cached?.meta.ttl,
      etag: cached?.meta.etag,
      lastModified: cached?.meta.lastModified,
    );

    await store.write(pending.key, Stored(value: currentValue, meta: meta));
    notifyObservers((o) => o.onStore(pending.key));
    onConfirmed(pending.key);
    await notifyWatchers(pending.key);
    await performInvalidations(pending.invalidates, pending.invalidateTags);

    // Remove by identity: if this mutation was removed from the queue
    // while in flight, removing the first element would drop an
    // unrelated mutation instead.
    _pendingMutations.remove(pending);
    if (outbox != null) {
      unawaited(_deleteFromOutbox(pending.id));
    }
    pending.settle(outcome);
    _notifyChanged();
  }

  /// Settles [pending] as a terminal failure and removes it from the queue
  /// and the outbox. Used for non-retryable send errors and for conflicts
  /// that could not be resolved; in both cases the mutation is done — no
  /// further attempts are made.
  void _removeAndFail(PendingMutation<T> pending, Object e, StackTrace st) {
    pending.status = PendingMutationStatus.failed;
    _notifyChanged();

    _pendingMutations.remove(pending);
    if (outbox != null) {
      unawaited(_deleteFromOutbox(pending.id));
    }
    notifyObservers((o) =>
        o.onMutationRetryExhausted(pending.key, pending.retryCount + 1, e));
    pending.settle(MutationFailure<T>(
      error: e,
      stackTrace: st,
      retried: pending.retryCount,
    ));
    _notifyChanged();
  }

  /// Settles [pending] as a deterministic server rejection (a `Rejected`
  /// verdict from send): removed from the queue and the outbox, handle
  /// settled with [MutationRejected], and
  /// [SyncacheObserver.onMutationRejected] fired.
  ///
  /// Deliberately no store write, no invalidations, and no watcher
  /// refetch: the optimistic value stays visible (consistent with the
  /// failure semantics), and invalidating would refetch server state — a
  /// hidden rollback that contradicts the documented policy. An app that
  /// wants the server state after a rejection invalidates the key itself
  /// off `onMutationRejected`.
  ///
  /// This is a *settled, understood* decision, distinct from
  /// [_removeAndFail] (exhausted budget / unresolvable error): no
  /// `onMutationRetryExhausted` fires.
  void _rejectPending(PendingMutation<T> pending, Object? reason) {
    pending.status = PendingMutationStatus.failed;
    _notifyChanged();

    _pendingMutations.remove(pending);
    if (outbox != null) {
      unawaited(_deleteFromOutbox(pending.id));
    }
    notifyObservers((o) => o.onMutationRejected(pending.key, reason));
    pending.settle(MutationRejected<T>(reason));
    _notifyChanged();
  }

  /// Resolves a [SyncacheConflictException] thrown by [pending]'s send.
  ///
  /// Consults the per-call [PendingMutation.conflictResolver], falling back
  /// to the cache-wide [MutationQueue.conflictResolver]. On success the
  /// resolved value is written via [_settleConfirmed] and the handle
  /// settles with a [MutationResolved] outcome — the mutation is removed
  /// from the queue and its outbox record deleted (resolved, not retried).
  ///
  /// Without any resolver, or when the resolver throws, the mutation fails
  /// terminally with a [MutationFailure]: retrying a conflict would just
  /// conflict again.
  Future<void> _handleConflict(
    PendingMutation<T> pending,
    SyncacheConflictException<T> conflict,
    StackTrace st,
  ) async {
    notifyObservers((o) => o.onMutationConflict(pending.key, conflict));

    final resolver = pending.conflictResolver ?? conflictResolver;
    if (resolver == null) {
      // Nothing to consult — a 409 would only conflict again, so fail
      // terminally instead of retrying.
      notifyObservers((o) => o.onMutationError(pending.key, conflict, st));
      _removeAndFail(pending, conflict, st);
      return;
    }

    try {
      final resolvedValue = await resolver.resolve(
        optimisticValue: pending.optimisticValue,
        serverValue: conflict.serverValue,
        payload: pending.payload,
      );
      await _settleConfirmed(
        pending,
        resolvedValue,
        MutationResolved<T>(resolvedValue, wasConflict: true),
        (key) => notifyObservers((o) => o.onMutationResolved(key)),
      );
    } catch (e, resolverSt) {
      // A throwing resolver is terminal too: retrying would throw again.
      notifyObservers((o) => o.onMutationError(pending.key, e, resolverSt));
      _removeAndFail(pending, e, resolverSt);
    }
  }
}
