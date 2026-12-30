import 'pending_mutation_record.dart';

/// Everything a [Mutation.send] implementation may need.
///
/// The context is the single extension point for send inputs: new fields
/// land here, never as new [Mutation.send] parameters (which would break
/// every implementation again).
///
/// ```dart
/// Mutation<User>(
///   apply: (user) => user.copyWith(name: 'New Name'),
///   send: (ctx) async {
///     final response = await api.updateUser(
///       ctx.value,
///       idempotencyKey: ctx.operationId, // null for pre-0.7.0 records
///     );
///     return MutationVerdict.applied(User.fromJson(response));
///   },
/// )
/// ```
class MutationSendContext<T> {
  /// The optimistic value — the single argument `send` received before
  /// 0.7.0. This is the value [Mutation.apply] produced (possibly rebased
  /// on top of an earlier same-key mutation's confirmed value).
  final T value;

  /// Stable idempotency key for this mutation's record: it survives
  /// retries **and** crash-replay (it is persisted on the record).
  ///
  /// Null only for records persisted by versions before 0.7.0, which have
  /// no stored id. Forward a dedup key to the server (e.g. an
  /// `Idempotency-Key` header or a payload field) only when this is
  /// non-null — never synthesize a fallback from other identifiers, which
  /// are not globally unique across devices.
  ///
  /// See the README's "Replay safety" checklist for which endpoints need
  /// it (POST-shaped ones; PUT/DELETE are naturally idempotent).
  final String? operationId;

  /// The coalescing axis supplied at `mutate(entityKey: ...)` time, when
  /// keyed coalescing is used. Null when the mutation was enqueued without
  /// an `entityKey`.
  final String? entityKey;

  /// The intent kind supplied at `mutate(mutationKind: ...)` time. Null
  /// when the mutation was enqueued without keyed coalescing.
  final MutationKind? mutationKind;

  /// 0-based count of prior send attempts of this record **in this
  /// process** (0 on the first send). Not persisted; resets on recovery.
  ///
  /// This is the *honest* attempt counter — it advances on every send,
  /// whether the retry was budget-driven (`retryIf`/`maxAttempts`) or
  /// server-advised ([Retry], which does not consume the budget). Use it
  /// for logging and jitter math; use [MutationHandle.outcome] /
  /// `MutationFailure.retried` for budget accounting.
  final int attempt;

  /// Creates a send context. The mutation queue is the only intended
  /// caller; applications only ever *receive* contexts.
  const MutationSendContext({
    required this.value,
    this.operationId,
    this.entityKey,
    this.mutationKind,
    this.attempt = 0,
  });

  @override
  String toString() =>
      'MutationSendContext(attempt: $attempt, operationId: $operationId, '
      'entityKey: $entityKey, mutationKind: $mutationKind)';
}

/// The outcome of one send attempt, returned instead of thrown.
///
/// Returning a verdict is the first-class way for a send to report what the
/// server decided. Throwing remains fully supported as the legacy
/// classification path (`retryIf`/`maxAttempts`, plus
/// [SyncacheConflictException] for conflicts); a throw always wins over a
/// returned verdict because a send that throws never completes normally.
///
/// Verdict semantics:
///
/// - [Applied] — the write landed; settle successfully with the value.
/// - [Retry] — transient per the server; re-attempt after an optional
///   server-advised delay. Server-advised retries do **not** consume
///   `MutationRetryConfig.maxAttempts`, and **no** `onMutationRetry`
///   observer event fires (that event reports errors; pacing is not an
///   error — the re-attempt is visible through the status stream as
///   `syncing → retrying → syncing`).
/// - [Rejected] — the server deterministically rejected the write (4xx
///   class). Terminal: the record is removed, the handle settles with
///   `MutationRejected`, the optimistic value stays visible in the cache,
///   and `SyncacheObserver.onMutationRejected` fires. Never retried.
sealed class MutationVerdict<T> {
  /// Successful outcome: the server applied the write and [value] is the
  /// confirmed state.
  const factory MutationVerdict.applied(T value) = Applied<T>;

  /// Transient failure per the server: re-attempt after [after].
  ///
  /// A null [after] falls back to the configured retry backoff, keyed on
  /// the context's [MutationSendContext.attempt] counter so delays grow
  /// even though the retry budget is not consumed.
  const factory MutationVerdict.retry([Duration? after]) = Retry<T>;

  /// Deterministic rejection (4xx-class). Terminal; never retried.
  const factory MutationVerdict.rejected([Object? reason]) = Rejected<T>;

  const MutationVerdict();
}

/// The server applied the write; the confirmed value replaces the
/// optimistic value in the cache, exactly as a returned value did before
/// 0.7.0.
class Applied<T> extends MutationVerdict<T> {
  /// The server-confirmed state.
  final T value;

  /// @nodoc
  const Applied(this.value);

  @override
  String toString() => 'Applied($value)';
}

/// Transient per the server: re-attempt after [after].
class Retry<T> extends MutationVerdict<T> {
  /// Server-advised delay before the next attempt (e.g. a parsed
  /// `Retry-After` header). Null: use the configured backoff.
  final Duration? after;

  /// @nodoc
  const Retry([this.after]);

  @override
  String toString() => 'Retry(after: $after)';
}

/// The server deterministically rejected the write (4xx-class). Terminal:
/// the record is removed and the handle settles with `MutationRejected`.
/// The optimistic value stays visible in the cache — Syncache does not
/// roll it back or refetch; an app that wants the server state invalidates
/// the key itself after observing the rejection.
class Rejected<T> extends MutationVerdict<T> {
  /// Anything the send wants to surface to the UI/logs (e.g. the parsed
  /// validation errors from the response body).
  final Object? reason;

  /// @nodoc
  const Rejected([this.reason]);

  @override
  String toString() => 'Rejected(reason: $reason)';
}
