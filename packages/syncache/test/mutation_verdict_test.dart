import 'dart:async';

import 'package:syncache/syncache.dart';
import 'package:test/test.dart';

/// Observer recording mutation lifecycle events for verdict tests.
class VerdictObserver extends SyncacheObserver {
  final List<String> events = [];

  @override
  void onMutationSuccess(String key) => events.add('success:$key');

  @override
  void onMutationRejected(String key, Object? reason) =>
      events.add('rejected:$key:$reason');

  @override
  void onMutationRetryExhausted(String key, int totalAttempts, Object e) =>
      events.add('exhausted:$key:$totalAttempts');

  @override
  void onMutationRetry(String key, int attempt, Object error, Duration delay) =>
      events.add('retry:$key:$attempt');

  @override
  void onStore(String key) => events.add('store:$key');
}

/// Backoff recording the attempt indexes it is asked about.
class RecordingBackoff {
  final List<int> attempts = [];

  Duration delay(int attempt) {
    attempts.add(attempt);
    return const Duration(milliseconds: 1);
  }
}

/// A toggleable non-reactive network.
class ToggleNetwork implements Network {
  @override
  bool isOnline = true;
}

void main() {
  late MemoryStore<String> store;
  late VerdictObserver observer;

  setUp(() {
    store = MemoryStore<String>();
    observer = VerdictObserver();
  });

  Future<Syncache<String>> online(
    MutationOutbox? outbox, {
    MutationRetryConfig? retry,
    ConflictResolver<String>? conflictResolver,
  }) =>
      Future.value(Syncache<String>(
        store: store,
        outbox: outbox,
        observers: [observer],
        mutationRetry: retry,
        conflictResolver: conflictResolver,
      ));

  group('Applied verdict', () {
    test(
        'settles MutationSuccess, replaces the optimistic value, removes '
        'the outbox record', () async {
      final outbox = MemoryMutationOutbox();
      final cache = await online(outbox);
      await cache.set(key: 'k', value: 'original');

      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async => MutationVerdict.applied('${ctx.value}-ok'),
        ),
      );

      final outcome = await handle.outcome;
      expect(outcome, isA<MutationSuccess<String>>());
      expect((outcome as MutationSuccess<String>).serverValue, 'optimistic-ok');
      expect((await store.read('k'))!.value, 'optimistic-ok');
      expect(cache.pendingMutationCount, 0);
      expect(await outbox.loadAll(), isEmpty);
      expect(observer.events, contains('success:k'));
    });

    test('the context carries the optimistic value on the first attempt',
        () async {
      final cache = await online(null);
      await cache.set(key: 'k', value: 'base');
      String? seen;
      await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (v) => '$v!',
          send: (ctx) async {
            seen = ctx.value;
            return MutationVerdict.applied('done');
          },
        ),
      );
      expect(seen, 'base!');
    });
  });

  group('Rejected verdict', () {
    test(
        '4xx-class rejection settles once: one send, record removed, '
        'observer notified, no retry budget burn', () async {
      final outbox = MemoryMutationOutbox();
      final cache = await online(outbox);
      await cache.set(key: 'k', value: 'original');

      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async {
            sends++;
            return MutationVerdict.rejected({'field': 'too long'});
          },
        ),
      );

      final outcome = await handle.outcome;
      expect(sends, 1, reason: 'never retried');
      expect(outcome, isA<MutationRejected<String>>());
      expect(
          (outcome as MutationRejected<String>).reason, {'field': 'too long'});
      expect(cache.pendingMutationCount, 0);
      expect(await outbox.loadAll(), isEmpty,
          reason: 'record removed, not replayed');
      expect(observer.events, contains('rejected:k:{field: too long}'));
      expect(
        observer.events.where((e) => e.startsWith('exhausted:')),
        isEmpty,
        reason: 'rejection is a settled decision, not budget exhaustion',
      );
      expect(observer.events.where((e) => e.startsWith('retry:')), isEmpty);
    });

    test('the optimistic value stays visible and nothing is written', () async {
      final cache = await online(null);
      await cache.set(key: 'k', value: 'confirmed');

      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async => MutationVerdict.rejected('422'),
        ),
      );
      await handle.outcome;

      expect((await store.read('k'))!.value, 'optimistic',
          reason: 'optimistic value stays visible (no hidden rollback)');
      expect(
        observer.events.where((e) => e.startsWith('store:k')),
        hasLength(2),
        reason: 'exactly the initial set() and the optimistic apply — '
            'the rejection itself performs no store write and no '
            'invalidation refetch',
      );
    });

    test('works through ScopedSyncache', () async {
      final outbox = MemoryMutationOutbox();
      final cache = await online(outbox);
      final scoped = cache.scoped('user:1');
      await cache.set(key: 'user:1:k', value: 'v');

      final handle = await scoped.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async => MutationVerdict.rejected(null),
        ),
      );
      expect(await handle.outcome, isA<MutationRejected<String>>());
      expect(await outbox.loadAll(), isEmpty);
    });
  });

  group('Retry verdict', () {
    test('honors the server-advised delay; maxAttempts: 0 still retries',
        () async {
      final cache = await online(
        null,
        retry: MutationRetryConfig(maxAttempts: 0),
      );
      await cache.set(key: 'k', value: 'v');

      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async {
            sends++;
            if (sends == 1) {
              return MutationVerdict.retry(const Duration(milliseconds: 30));
            }
            return MutationVerdict.applied('ok');
          },
        ),
      );

      final outcome = await handle.outcome;
      expect(outcome, isA<MutationSuccess<String>>(),
          reason: 'maxAttempts: 0 does not block a server-advised retry');
      expect(sends, 2);
    });

    test('fires no onMutationRetry (pacing is not an error)', () async {
      final cache = await online(null);
      await cache.set(key: 'k', value: 'v');
      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async {
            sends++;
            if (sends == 1) {
              return MutationVerdict.retry(const Duration(milliseconds: 1));
            }
            return MutationVerdict.applied('ok');
          },
        ),
      );
      await handle.outcome;
      expect(
        observer.events.where((e) => e.startsWith('retry:')),
        isEmpty,
        reason: 'onMutationRetry reports failures; pacing is not a failure',
      );
    });

    test(
        'null `after` backs off on the attempt counter — growing delays, '
        'budget untouched (no runaway)', () async {
      final backoff = RecordingBackoff();
      final cache = await online(
        null,
        retry: MutationRetryConfig(delay: backoff.delay, maxAttempts: 0),
      );
      await cache.set(key: 'k', value: 'v');

      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async {
            sends++;
            if (sends <= 3) return MutationVerdict.retry();
            return MutationVerdict.applied('ok');
          },
        ),
      );
      await handle.outcome;

      expect(sends, 4);
      expect(backoff.attempts, [0, 1, 2],
          reason: 'delay keyed on the attempt counter, growing — a '
              'retryCount-keyed delay would freeze at attempt 0 forever');
    });

    test(
        'a retry rescheduled while offline goes back to pending and is '
        're-attempted on the next flush', () async {
      final network = ToggleNetwork();
      final outbox = MemoryMutationOutbox();
      // With an outbox configured, mutate() resolves only after the
      // processing pass completes — deterministic sequencing.
      final cache = Syncache<String>(
        store: store,
        network: network,
        outbox: outbox,
        mutationRetry: MutationRetryConfig(maxAttempts: 0),
      );
      await cache.set(key: 'k', value: 'v');

      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async {
            sends++;
            if (sends == 1) {
              // Go offline during the send: when the Retry delay elapses
              // the pass must reschedule instead of re-sending.
              network.isOnline = false;
              return MutationVerdict.retry(const Duration(milliseconds: 1));
            }
            return MutationVerdict.applied('ok');
          },
        ),
      );

      expect(sends, 1);
      expect(handle.isSettled, isFalse);
      expect(cache.pendingMutationCount, 1,
          reason: 'rescheduled as pending, not dropped');
      expect(await outbox.loadAll(), hasLength(1),
          reason: 'the record stays durable for the next flush');

      network.isOnline = true;
      await cache.processPendingMutations();
      expect(sends, 2);
      expect(await handle.outcome, isA<MutationSuccess<String>>());
      expect(await outbox.loadAll(), isEmpty);
    });
  });

  group('Legacy throw path (unchanged semantics)', () {
    test(
        'retryIf:false settles immediately as MutationFailure + '
        'onMutationRetryExhausted', () async {
      final cache = await online(
        null,
        retry: MutationRetryConfig(retryIf: (_) => false),
      );
      await cache.set(key: 'k', value: 'v');

      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async {
            sends++;
            throw StateError('validation');
          },
        ),
      );

      final outcome = await handle.outcome;
      expect(sends, 1);
      expect(outcome, isA<MutationFailure<String>>());
      expect(observer.events, contains('exhausted:k:1'));
    });

    test('a thrown conflict beats any verdict (throw precedence)', () async {
      final cache = await online(null, conflictResolver: serverWins<String>());
      await cache.set(key: 'k', value: 'v');

      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async => throw SyncacheConflictException<String>(
            'server-state',
          ),
        ),
      );

      final outcome = await handle.outcome;
      expect(outcome, isA<MutationResolved<String>>());
      expect(
        (outcome as MutationResolved<String>).resolvedValue,
        'server-state',
      );
      expect(cache.pendingMutationCount, 0,
          reason: 'conflict settles; the never-returned verdict is moot');
    });
  });

  group('operationId', () {
    test('auto-generated, stable across retries, and surfaced to send',
        () async {
      final cache = await online(null);
      await cache.set(key: 'k', value: 'v');

      final seen = <String?>[];
      var sends = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async {
            seen.add(ctx.operationId);
            sends++;
            if (sends == 1) throw Exception('transient');
            return MutationVerdict.applied('ok');
          },
        ),
      );
      await handle.outcome;

      expect(seen, hasLength(2));
      expect(seen[0], isNotNull);
      expect(seen[0], seen[1], reason: 'stable across retries');
      expect(
        RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}'
                r'-[0-9a-f]{12}$')
            .hasMatch(seen[0]!),
        isTrue,
        reason: 'UUID-v4 shape',
      );
    });

    test('survives crash-replay byte-identical via the outbox', () async {
      final outbox = MemoryMutationOutbox();
      final network = ToggleNetwork()..isOnline = false;
      final first = Syncache<String>(
        store: store,
        network: network,
        outbox: outbox,
      );
      await first.set(key: 'k', value: 'v');
      await first.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (_) async => MutationVerdict.applied('never reached'),
        ),
      );
      expect(await outbox.loadAll(), hasLength(1),
          reason: 'precondition: the offline record is persisted');

      // Simulate process death: a fresh Syncache over the same outbox,
      // online, which recovers and flushes.
      final second = Syncache<String>(
        store: store,
        outbox: outbox,
      );
      final seen = <String?>[];
      final restored = await second.recoverPendingMutations((record) async {
        seen.add(record.operationId);
        return Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async {
            seen.add(ctx.operationId);
            return MutationVerdict.applied('ok');
          },
        );
      });
      expect(restored, 1);
      await pumpEventQueue();

      expect(seen, hasLength(2));
      expect(seen[0], isNotNull);
      expect(seen[0], seen[1],
          reason: 'the persisted id replays byte-identical');
      expect(second.pendingMutationCount, 0, reason: 'flushed after recovery');
    });

    test('mutate(operationId:) override is honored', () async {
      final cache = await online(null);
      await cache.set(key: 'k', value: 'v');
      String? seen;
      final handle = await cache.mutate(
        key: 'k',
        operationId: 'my-idempotency-key',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async {
            seen = ctx.operationId;
            return MutationVerdict.applied('ok');
          },
        ),
      );
      await handle.outcome;
      expect(seen, 'my-idempotency-key');
    });

    test('ids are unique across mutations', () async {
      final cache = await online(null);
      await cache.set(key: 'k', value: 'v');
      final seen = <String?>{};
      for (var i = 0; i < 5; i++) {
        final handle = await cache.mutate(
          key: 'k',
          mutation: Mutation<String>(
            apply: (v) => '$v$i',
            send: (ctx) async {
              seen.add(ctx.operationId);
              return MutationVerdict.applied('ok');
            },
          ),
        );
        await handle.outcome;
      }
      expect(seen, hasLength(5));
    });
  });

  group('attempt counter', () {
    test('advances across budget-driven retries', () async {
      final cache = await online(
        null,
        retry: MutationRetryConfig(
          maxAttempts: 1,
          delay: (_) => const Duration(milliseconds: 1),
        ),
      );
      await cache.set(key: 'k', value: 'v');

      final attempts = <int>[];
      final handle = await cache.mutate(
        key: 'k',
        mutation: Mutation<String>(
          apply: (_) => 'optimistic',
          send: (ctx) async {
            attempts.add(ctx.attempt);
            if (ctx.attempt == 0) throw Exception('transient');
            return MutationVerdict.applied('ok');
          },
        ),
      );
      await handle.outcome;
      expect(attempts, [0, 1],
          reason: '0-based, advancing across a budget-driven retry');
    });
  });
}
