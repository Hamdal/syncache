import 'dart:async';

import 'package:syncache/syncache.dart';
import 'package:test/test.dart';

class ToggleNetwork implements Network {
  @override
  bool isOnline = true;
}

void main() {
  late MemoryStore<String> store;
  late MemoryMutationOutbox outbox;
  late ToggleNetwork network;
  late Syncache<String> cache;

  setUp(() {
    store = MemoryStore<String>();
    outbox = MemoryMutationOutbox();
    network = ToggleNetwork()..isOnline = false;
    cache = Syncache<String>(
      store: store,
      network: network,
      outbox: outbox,
    );
  });

  Future<MutationHandle<String>> enqueueScoped(
    String scope,
    String content,
  ) async {
    await cache.set(key: '$scope:notes', value: 'seed');
    final scoped = cache.scoped(scope);
    return scoped.mutate(
      key: 'notes',
      optimisticSnapshot: content,
      mutation: Mutation<String>(
        apply: (_) => content,
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ),
    );
  }

  test(
      'clears one scope, leaves other scopes untouched (queue + outbox), '
      'returns the count, settles handles', () async {
    final hA = await enqueueScoped('account:A', 'A-edit');
    final hB = await enqueueScoped('account:B', 'B-edit');
    await cache.set(key: 'global:notes', value: 'g');
    await cache.mutate(
      key: 'global:notes',
      mutation: Mutation<String>(
        apply: (_) => 'global-edit',
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ),
    );

    final count = await cache.clearScopeMutations('account:A');

    expect(count, 1);
    expect(await hA.outcome, isA<MutationDiscarded<String>>());
    expect(hB.isSettled, isFalse);
    expect(cache.pendingMutationCount, 2,
        reason: "B's pending mutation and the unscoped one stay");
    expect((await outbox.loadAll()).map((r) => r.key),
        ['account:B:notes', 'global:notes'],
        reason: 'the durable half: A’s record is deleted from the outbox');
  });

  test(
      'account-switch simulation: a signed-out account’s records never '
      'replay into the next session', () async {
    await enqueueScoped('account:A', 'A-edit');
    await enqueueScoped('account:B', 'B-edit');

    // Sign-out teardown, in the documented order.
    final cleared = await cache.clearScopeMutations('account:A');
    expect(cleared, 1);

    // New session recovers from the same outbox.
    final nextSession = Syncache<String>(
      store: store,
      network: ToggleNetwork(), // online
      outbox: outbox,
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    final restoredKeys = <String>[];
    final restored = await nextSession.recoverPendingMutations((record) {
      restoredKeys.add(record.key);
      return Future.value(Mutation<String>(
        apply: (_) => record.optimisticSnapshot as String? ?? 'x',
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ));
    });

    expect(restored, 1);
    expect(restoredKeys, ['account:B:notes'],
        reason: 'zero of account A’s records replay');
  });

  test(
      'in-flight mutations are neutralized: the request cannot be '
      'retracted, but it is marked discard-on-settle and its record dies '
      'now', () async {
    final outbox = MemoryMutationOutbox();
    await cache.set(key: 'account:A:notes', value: 'v');
    final gate = Completer<void>();
    final online = ToggleNetwork()..isOnline = true;
    final live = Syncache<String>(
      store: store,
      network: online,
      outbox: outbox,
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    final h = live.mutate(
      key: 'account:A:notes',
      optimisticSnapshot: 'optimistic',
      mutation: Mutation<String>(
        apply: (_) => 'optimistic',
        send: (ctx) async {
          await gate.future;
          return MutationVerdict.applied('server');
        },
      ),
    );
    while (live.pendingMutationsSnapshot.isEmpty ||
        live.pendingMutationsSnapshot.first.status !=
            PendingMutationStatus.syncing) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect((await outbox.loadAll()).map((r) => r.key), ['account:A:notes']);

    // The clear counts the in-flight mutation and deletes its durable
    // record immediately — a crash mid-request can no longer replay it.
    expect(await live.clearScopeMutations('account:A'), 1);
    expect(await outbox.loadAll(), isEmpty,
        reason: 'the in-flight record is deleted during the clear');
    expect(live.pendingMutationCount, 1,
        reason: 'still in the queue until its attempt settles');

    // The request lands: it settles success as usual (the write happened).
    gate.complete();
    final outcome = await (await h).outcome;
    expect(outcome, isA<MutationSuccess<String>>());
    expect(live.pendingMutationCount, 0);
    expect(await outbox.loadAll(), isEmpty);
  });

  test(
      'an in-flight mutation failing AFTER the scope clear is dropped: '
      'no retry, handle discarded, record gone — the signed-out write '
      'cannot replay into the next session', () async {
    final outbox = MemoryMutationOutbox();
    await cache.set(key: 'account:A:notes', value: 'v');
    final gate = Completer<void>();
    final network = ToggleNetwork()..isOnline = true;
    var sends = 0;
    final live = Syncache<String>(
      store: store,
      network: network,
      outbox: outbox,
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    final hFuture = live.mutate(
      key: 'account:A:notes',
      optimisticSnapshot: 'optimistic',
      mutation: Mutation<String>(
        apply: (_) => 'optimistic',
        send: (ctx) async {
          sends++;
          await gate.future;
          throw Exception('transient failure');
        },
      ),
    );
    while (live.pendingMutationsSnapshot.isEmpty ||
        live.pendingMutationsSnapshot.first.status !=
            PendingMutationStatus.syncing) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }

    // Sign-out mid-request; the network dies right after.
    expect(await live.clearScopeMutations('account:A'), 1);
    network.isOnline = false;
    gate.complete();

    final outcome = await (await hFuture).outcome;
    expect(outcome, isA<MutationDiscarded<String>>(),
        reason: 'the failure is not retried — the caller already decided');
    expect(sends, 1, reason: 'the retry loop never re-sends it');
    expect(await outbox.loadAll(), isEmpty, reason: 'nothing durable remains');

    // The next session recovers nothing: the leak is closed.
    final nextSession = Syncache<String>(
      store: store,
      network: ToggleNetwork()..isOnline = true,
      outbox: outbox,
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    expect(
        await nextSession.recoverPendingMutations((record) async {
          return Mutation<String>(
            apply: (_) => record.optimisticSnapshot as String? ?? 'x',
            send: (ctx) async => MutationVerdict.applied(ctx.value),
          );
        }),
        0);
  });

  test(
      'an in-flight mutation returning a Retry verdict after the scope '
      'clear is dropped, not paced', () async {
    final outbox = MemoryMutationOutbox();
    await cache.set(key: 'account:A:notes', value: 'v');
    final gate = Completer<void>();
    final network = ToggleNetwork()..isOnline = true;
    var sends = 0;
    final live = Syncache<String>(
      store: store,
      network: network,
      outbox: outbox,
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    final hFuture = live.mutate(
      key: 'account:A:notes',
      optimisticSnapshot: 'optimistic',
      mutation: Mutation<String>(
        apply: (_) => 'optimistic',
        send: (ctx) async {
          sends++;
          await gate.future;
          return MutationVerdict.retry(const Duration(milliseconds: 5));
        },
      ),
    );
    while (live.pendingMutationsSnapshot.isEmpty ||
        live.pendingMutationsSnapshot.first.status !=
            PendingMutationStatus.syncing) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }

    expect(await live.clearScopeMutations('account:A'), 1);
    gate.complete();

    final outcome = await (await hFuture).outcome;
    expect(outcome, isA<MutationDiscarded<String>>());
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(sends, 1, reason: 'the Retry verdict is never paced');
    expect(await outbox.loadAll(), isEmpty);
  });

  test(
      'prefix matching is scope-exact: account:1 does not reach '
      'account:1x', () async {
    final h1 = await enqueueScoped('account:1', 'one');
    final h1x = await enqueueScoped('account:1x', 'one-x');

    expect(await cache.clearScopeMutations('account:1'), 1);
    expect(h1.isSettled, isTrue);
    expect(h1x.isSettled, isFalse);
    expect(cache.pendingMutationsSnapshot.single.key, 'account:1x:notes');
  });

  test('unscoped (prefix-less) keys are never touched by a scope clear',
      () async {
    await cache.set(key: 'notes', value: 'v');
    await cache.mutate(
      key: 'notes',
      mutation: Mutation<String>(
        apply: (_) => 'edit',
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ),
    );

    expect(await cache.clearScopeMutations('account:A'), 0);
    expect(cache.pendingMutationCount, 1);
  });

  test(
      'ScopedSyncache.clearPendingMutations clears only its own scope; '
      'clearAllPendingMutations clears everything', () async {
    final scopedA = cache.scoped('account:A');
    final scopedB = cache.scoped('account:B');
    await enqueueScoped('account:A', 'A-edit');
    await enqueueScoped('account:B', 'B-edit');

    expect(await scopedA.clearPendingMutations(), 1);
    expect(cache.pendingMutationCount, 1);
    expect(cache.pendingMutationsSnapshot.single.key, 'account:B:notes');

    scopedB.clearAllPendingMutations();
    expect(cache.pendingMutationCount, 0);
    expect(await outbox.loadAll(), isEmpty);
  });

  test('clearing an empty or unknown scope returns 0', () async {
    expect(await cache.clearScopeMutations('account:A'), 0);
    expect(await cache.clearScopeMutations('never-used'), 0);
  });
}
