import 'mutation_verdict.dart';

/// Describes an optimistic mutation operation.
///
/// A [Mutation] consists of two functions:
/// - [apply]: Immediately transforms the cached value (optimistic update)
/// - [send]: Persists the change to the server (async sync), reporting a
///   [MutationVerdict]
///
/// This enables optimistic UI updates where the local cache is updated
/// immediately while the server sync happens in the background.
///
/// Example:
/// ```dart
/// await cache.mutate(
///   key: 'user:123',
///   mutation: Mutation<User>(
///     // Optimistically update the local cache
///     apply: (user) => user.copyWith(name: 'New Name'),
///     // Sync to server
///     send: (ctx) async {
///       final response = await api.updateUser(ctx.value);
///       return MutationVerdict.applied(User.fromJson(response));
///     },
///   ),
/// );
/// ```
///
/// ## Verdicts vs. throws
///
/// Returning a verdict is the first-class way to report the server's
/// decision:
/// - `MutationVerdict.applied(value)` — the write landed.
/// - `MutationVerdict.retry(after:)` — transient per the server (e.g. a
///   parsed `Retry-After`); retried without consuming the retry budget.
/// - `MutationVerdict.rejected(reason)` — deterministic 4xx-class
///   rejection; settles once, never retried, surfaces via
///   `SyncacheObserver.onMutationRejected` and a `MutationRejected`
///   outcome.
///
/// Throwing remains supported as the legacy path: a thrown error goes
/// through `retryIf`/`maxAttempts` (or the conflict resolver when the
/// error is a `SyncacheConflictException`). A throw always wins over a
/// returned verdict — a send that throws never completes normally.
///
/// If [send] fails (throws), the mutation remains in the sync queue. It is
/// retried automatically when a `ReactiveNetwork` reports that the network
/// is back online (e.g. `FlutterNetwork`), when
/// `Syncache.processPendingMutations` is called, or when the next mutation
/// is enqueued while online. Pass a `payload` (with a [MutationOutbox]
/// configured) to also persist queued mutations so they survive process
/// death; replay them at startup with `Syncache.recoverPendingMutations`.
class Mutation<T> {
  /// Transforms the current cached value into the new optimistic value.
  ///
  /// This function is called synchronously to update the local cache
  /// immediately, providing instant feedback to the user.
  final T Function(T current) apply;

  /// Sends the mutated value to the server and reports the verdict.
  ///
  /// The context carries the optimistic [MutationSendContext.value] (which
  /// may have been rebased on top of an earlier same-key mutation's
  /// confirmed value), the stable [MutationSendContext.operationId]
  /// idempotency key, and the per-process
  /// [MutationSendContext.attempt] counter.
  ///
  /// The verdict decides the outcome:
  /// - `Applied(value)`: the returned value replaces the optimistic value
  ///   in the cache, ensuring eventual consistency with the server.
  /// - `Retry(after:)`: retried after the (optional) server-advised delay
  ///   without consuming `MutationRetryConfig.maxAttempts`. No
  ///   `onMutationRetry` event fires — pacing is not an error; the
  ///   re-attempt is visible via the status stream.
  /// - `Rejected(reason)`: the mutation settles terminally — removed from
  ///   the queue and outbox, `MutationRejected` outcome,
  ///   `onMutationRejected` observer event, optimistic value left visible.
  ///   Never retried.
  ///
  /// If this function **throws**, the mutation remains queued: the error
  /// goes through `retryIf`/`maxAttempts`, except
  /// `SyncacheConflictException` (typically thrown for an HTTP 409), which
  /// is never retried — the configured [ConflictResolver] decides the
  /// final value instead and the mutation settles with a
  /// `MutationResolved` outcome.
  final Future<MutationVerdict<T>> Function(MutationSendContext<T> ctx) send;

  /// Creates a [Mutation] with the given [apply] and [send] functions.
  const Mutation({required this.apply, required this.send});
}
