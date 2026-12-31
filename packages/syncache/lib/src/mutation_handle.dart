import 'dart:async';

/// The terminal outcome of a submitted optimistic mutation.
///
/// Obtain an outcome through [MutationHandle.outcome] and destructure it
/// with a switch expression:
///
/// ```dart
/// final handle = await cache.mutate(
///   key: 'user:123',
///   mutation: Mutation<User>(...),
/// );
///
/// switch (await handle.outcome) {
///   case MutationSuccess(:final serverValue):
///     print('Server confirmed: $serverValue');
///   case MutationResolved(:final resolvedValue, :final wasConflict):
///     print('A conflict was resolved to: $resolvedValue');
///   case MutationFailure(:final error, :final retried):
///     print('Gave up after $retried retries: $error');
///   case MutationDiscarded():
///     print('Removed from the queue before syncing');
/// }
/// ```
sealed class MutationOutcome<T> {
  const MutationOutcome();
}

/// The server accepted the mutation.
class MutationSuccess<T> extends MutationOutcome<T> {
  /// The value confirmed by the server — the result of
  /// [Mutation.send]. This is the value that replaced the optimistic
  /// value in the cache.
  final T serverValue;

  const MutationSuccess(this.serverValue);

  @override
  String toString() => 'MutationSuccess($serverValue)';
}

/// The mutation failed for good, or used up its retry attempts. The
/// optimistic value remains in the cache until the entry is refetched or
/// invalidated.
///
/// With an outbox, a mutation that merely ran out of retries is still queued
/// and may yet be delivered by a later flush; this outcome reports the first
/// time it gave up. See `MutationRetryConfig.keepWhenExhausted`.
class MutationFailure<T> extends MutationOutcome<T> {
  /// The error from the last failed send attempt.
  final Object error;

  /// The stack trace of the last failed send attempt.
  final StackTrace stackTrace;

  /// How many retry attempts were made after the initial failure
  /// (0 when the very first attempt failed and retries were disabled).
  final int retried;

  const MutationFailure({
    required this.error,
    required this.stackTrace,
    required this.retried,
  });

  @override
  String toString() => 'MutationFailure(error: $error, retried: $retried)';
}

/// The mutation was removed from the queue before the server confirmed it:
/// via [Syncache.clearPendingMutations], [Syncache.removePendingMutation],
/// or [Syncache.dispose].
///
/// Note: if the mutation was already in flight when it was removed, the
/// request may still have reached the server — discarding only guarantees
/// that Syncache stopped tracking it.
class MutationDiscarded<T> extends MutationOutcome<T> {
  const MutationDiscarded();

  @override
  String toString() => 'MutationDiscarded()';
}

/// The mutation hit a server-side conflict ([SyncacheConflictException]
/// thrown from [Mutation.send]) and the configured [ConflictResolver]
/// produced the final value.
///
/// The mutation is **not** retried and its outbox record is removed: the
/// conflict is considered settled. [resolvedValue] is what the resolver
/// returned — it (with any mutations queued behind it re-applied) is the
/// value now in the cache.
///
/// ```dart
/// switch (await handle.outcome) {
///   case MutationResolved(:final resolvedValue):
///     print('Merged; final value: $resolvedValue');
///   case MutationSuccess():
///     // ...
/// }
/// ```
class MutationResolved<T> extends MutationOutcome<T> {
  /// The value produced by the [ConflictResolver] for this mutation.
  final T resolvedValue;

  /// Whether this outcome originates from a conflict. Syncache only settles
  /// [MutationResolved] for resolved conflicts today, so this is always
  /// `true`; the flag keeps outcome handling uniform for future resolution
  /// paths.
  final bool wasConflict;

  const MutationResolved(this.resolvedValue, {this.wasConflict = true});

  @override
  String toString() =>
      'MutationResolved($resolvedValue, wasConflict: $wasConflict)';
}

/// The mutation was **superseded**: a newer mutation targeting the same
/// [PendingMutationRecord.entityKey] replaced it before it was sent (keyed
/// coalescing — see `Syncache.mutate(entityKey:, mutationKind:)`).
///
/// The optimistic update the superseded mutation applied to the cache is
/// already subsumed by the survivor's (computed at its own enqueue, on top
/// of the superseded one), so no store write and no refetch happens. The
/// survivor inherits the superseded mutation's outbox position, preserving
/// cross-entity ordering.
///
/// ```dart
/// switch (await handle.outcome) {
///   case MutationSuperseded(:final supersededById):
///     print('A newer edit ($supersededById) replaced this one');
///   // ...
/// }
/// ```
class MutationSuperseded<T> extends MutationOutcome<T> {
  /// The id of the surviving mutation that replaced this one.
  final String supersededById;

  const MutationSuperseded(this.supersededById);

  @override
  String toString() => 'MutationSuperseded(supersededById: $supersededById)';
}

/// A mutation's [Mutation.send] returned a [Rejected] verdict: the server
/// deterministically rejected the write (4xx-class). Terminal — the
/// mutation is removed from the queue and its outbox record deleted, and
/// it is **never retried**.
///
/// The optimistic value stays visible in the cache (Syncache does not roll
/// it back or refetch); [reason] carries whatever the send surfaced from
/// the response (parsed validation errors, a status code, …) for the UI.
/// `SyncacheObserver.onMutationRejected` fires alongside this outcome.
///
/// Distinct from [MutationFailure] on purpose: a rejection is a *settled,
/// understood* server decision ("this write is invalid"), not an exhausted
/// retry budget — the two should never be conflated by UI code.
class MutationRejected<T> extends MutationOutcome<T> {
  /// Whatever the send attached to the [Rejected] verdict.
  final Object? reason;

  const MutationRejected([this.reason]);

  @override
  String toString() => 'MutationRejected(reason: $reason)';
}

/// A handle for awaiting the server-side outcome of one specific mutation.
///
/// Returned by [Syncache.mutate]. The optimistic update is applied before
/// the handle is returned (as before); awaiting [outcome] waits until the
/// server confirmed the mutation, its retries were exhausted, or it was
/// discarded.
///
/// ```dart
/// final handle = await cache.mutate(
///   key: 'todo:1',
///   mutation: Mutation<Todo>(...),
/// );
/// // The optimistic value is already visible here.
///
/// final outcome = await handle.outcome;
/// if (outcome is MutationSuccess<Todo>) {
///   navigateWithConfirmed(outcome.serverValue);
/// }
/// ```
class MutationHandle<T> {
  final Completer<MutationOutcome<T>> _completer;

  /// Internal: creates a handle backed by `completer`. Called by the
  /// mutation queue when a mutation is submitted — application code should
  /// only ever *receive* handles from `Syncache.mutate`.
  const MutationHandle.fromCompleter(this._completer);

  /// Resolves when the mutation reaches a terminal outcome:
  /// [MutationSuccess], [MutationResolved], [MutationRejected],
  /// [MutationFailure], [MutationDiscarded], or [MutationSuperseded]
  /// (keyed coalescing — switch exhaustively; the set is sealed).
  ///
  /// The future never errors — failures are delivered as
  /// [MutationFailure] outcomes. It also never times out: a mutation that
  /// stays queued offline keeps the future pending until it is processed,
  /// removed, or the cache is disposed.
  Future<MutationOutcome<T>> get outcome => _completer.future;

  /// Whether the mutation has reached a terminal outcome.
  bool get isSettled => _completer.isCompleted;

  @override
  String toString() => isSettled
      ? 'MutationHandle(settled: ${_completer.future})'
      : 'MutationHandle(pending)';
}
