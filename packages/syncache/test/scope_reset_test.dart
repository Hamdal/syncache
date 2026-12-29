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

  test('in-flight mutations are exempt: the request cannot be retracted',
      () async {
    network.isOnline = false;
    await cache.set(key: 'account:A:notes', value: 'v');
    final gate = Completer<void>();
    final online = ToggleNetwork()..isOnline = true;
    final live = Syncache<String>(store: store, network: online);
    final h = live.mutate(
      key: 'account:A:notes',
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

    expect(await live.clearScopeMutations('account:A'), 0,
        reason: 'the in-flight mutation is exempt');
    expect(live.pendingMutationCount, 1);

    gate.complete();
    final handle = await h;
    final outcome = await handle.outcome;
    expect(outcome, isA<MutationSuccess<String>>());
    expect(live.pendingMutationCount, 0,
        reason: 'it settles on its own and its record is deleted then');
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
