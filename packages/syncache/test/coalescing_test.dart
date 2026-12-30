import 'dart:async';

import 'package:syncache/syncache.dart';
import 'package:test/test.dart';

/// A version-preconditioned fake backend: PUTs carrying a stale base
/// version are rejected with a 409-class error — the backend class where
/// FIFO replay silently loses the newest edit (the bug keyed coalescing
/// closes).
class PreconditionedBackend {
  final Map<String, ({String content, int version})> _rows = {};
  final List<String> sendLog = [];

  void seed(String entity, String content, int version) =>
      _rows[entity] = (content: content, version: version);

  /// All edits in the scenarios below are captured against base version 1
  /// (the row's version at offline-edit time), like a real client embedding
  /// `updated_at`/etag in each queued write.
  Future<void> put(String entity, String content, int baseVersion) async {
    sendLog.add('$entity#$content@$baseVersion');
    final row = _rows[entity];
    if (row != null && row.version != baseVersion) {
      throw Exception('409 stale write');
    }
    _rows[entity] = (content: content, version: (row?.version ?? 0) + 1);
  }

  String? contentOf(String entity) => _rows[entity]?.content;
}

class ToggleNetwork implements Network {
  @override
  bool isOnline = true;
}

class CoalescingObserver extends SyncacheObserver {
  final List<String> events = [];
  final List<(PendingMutationRecord, Object)> replayFailures = [];
  final List<Object> outboxErrors = [];

  @override
  void onMutationSuperseded(String key, String supersededById) =>
      events.add('superseded:$key:by:$supersededById');

  @override
  void onOutboxReplayFailed(PendingMutationRecord record, Object error) =>
      replayFailures.add((record, error));

  @override
  void onOutboxError(Object error) => outboxErrors.add(error);

  @override
  void onMutationRetryExhausted(String key, int totalAttempts, Object e) =>
      events.add('exhausted:$key:$totalAttempts');
}

/// An outbox whose Nth save (1-based) fails — for probing the crash-safe supersede
/// ordering guarantee when the survivor's save does not land.
class FlakyOutbox implements MutationOutbox {
  final MemoryMutationOutbox _inner = MemoryMutationOutbox();
  final int failAt;
  int _saves = 0;
  FlakyOutbox(this.failAt);

  @override
  Future<void> save(PendingMutationRecord record) async {
    if (++_saves == failAt) throw Exception('disk full');
    return _inner.save(record);
  }

  @override
  Future<List<PendingMutationRecord>> loadAll() => _inner.loadAll();

  @override
  Future<void> delete(String id) => _inner.delete(id);

  @override
  Future<void> clear() => _inner.clear();
}

void main() {
  late MemoryStore<String> store;
  late PreconditionedBackend backend;
  late MemoryMutationOutbox outbox;
  late ToggleNetwork network;
  late CoalescingObserver observer;
  late Syncache<String> cache;

  setUp(() {
    store = MemoryStore<String>();
    backend = PreconditionedBackend();
    outbox = MemoryMutationOutbox();
    network = ToggleNetwork();
    observer = CoalescingObserver();
    cache = Syncache<String>(
      store: store,
      network: network,
      outbox: outbox,
      observers: [observer],
      mutationRetry: MutationRetryConfig(
        maxAttempts: 2,
        delay: (_) => const Duration(milliseconds: 5),
      ),
    );
  });

  /// Enqueues an entity-keyed edit. With the network offline (and the
  /// outbox configured) the record persists and the handle stays pending —
  /// the offline-edit shape every scenario below starts from.
  Future<MutationHandle<String>> edit({
    String key = 'notes',
    required String entity,
    required String content,
    MutationKind kind = MutationKind.upsert,
    void Function(MutationSendContext<String> ctx)? onSend,
    Exception? sendError,
  }) {
    return cache.mutate(
      key: key,
      entityKey: entity,
      mutationKind: kind,
      optimisticSnapshot: content,
      mutation: Mutation<String>(
        apply: (_) => content,
        send: (ctx) async {
          onSend?.call(ctx);
          if (sendError != null && ctx.attempt == 0) throw sendError;
          await backend.put(entity, ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );
  }

  group('keyed-coalescing precedence table', () {
    test(
        'upsert replaces upsert: two offline edits of one note send ONCE '
        'with the newest content — no 409, no serverWins loss', () async {
      backend.seed('note:42', 'row-v1', 1);
      network.isOnline = false;
      await cache.set(key: 'notes', value: 'row-v1');
      final h1 = await edit(entity: 'note:42', content: 'edit1');
      final h2 = await edit(entity: 'note:42', content: 'edit2');

      expect(h1.isSettled, isTrue,
          reason: 'superseded settles the victim handle immediately');
      expect(h2.isSettled, isFalse);
      expect(await outbox.loadAll(), hasLength(1),
          reason: 'only the survivor record remains');

      network.isOnline = true;
      await cache.processPendingMutations();

      // The headline assertion: exactly one preconditioned PUT, carrying
      // the newest content against the enqueue-time base — accepted, no
      // conflict, no serverWins discard of edit2.
      expect(backend.sendLog, ['note:42#edit2@1']);
      expect(backend.contentOf('note:42'), 'edit2');

      final outcome = await h2.outcome;
      expect(outcome, isA<MutationSuccess<String>>());
      expect(await h1.outcome, isA<MutationSuperseded<String>>());
      expect(
        observer.events.any((e) => e.startsWith('superseded:notes:by:')),
        isTrue,
      );
    });

    test('upsert then delete: one tombstone replay carries the delete kind',
        () async {
      network.isOnline = false;
      await cache.set(key: 'notes', value: 'row-v1');
      MutationSendContext<String>? seen;
      await edit(entity: 'note:42', content: 'edit1');
      final h = await edit(
        entity: 'note:42',
        content: 'tombstone',
        kind: MutationKind.delete,
        onSend: (ctx) => seen = ctx,
      );

      network.isOnline = true;
      await cache.processPendingMutations();

      expect(backend.sendLog, ['note:42#tombstone@1']);
      expect(seen?.mutationKind, MutationKind.delete);
      expect(await h.outcome, isA<MutationSuccess<String>>());
    });

    test(
        'delete then re-create appends: both replay in order, never '
        'silently resurrecting', () async {
      network.isOnline = false;
      await cache.set(key: 'notes', value: 'row-v1');
      final hd = await edit(
        entity: 'note:42',
        content: 'tombstone',
        kind: MutationKind.delete,
      );
      final hc = await edit(entity: 'note:42', content: 'recreated');

      expect(hd.isSettled, isFalse,
          reason: 'the tombstone is NOT superseded by the re-create');
      expect(await outbox.loadAll(), hasLength(2));

      network.isOnline = true;
      await cache.processPendingMutations();

      expect(
          backend.sendLog,
          [
            'note:42#tombstone@1',
            'note:42#recreated@1',
          ],
          reason: 'server sees delete, then create — the honest order');
      expect(await hd.outcome, isA<MutationSuccess<String>>());
      expect(await hc.outcome, isA<MutationSuccess<String>>());
    });

    test('delete replaces delete: one tombstone', () async {
      network.isOnline = false;
      await cache.set(key: 'notes', value: 'row-v1');
      final h1 = await edit(
        entity: 'note:42',
        content: 'tombstone-1',
        kind: MutationKind.delete,
      );
      final h2 = await edit(
        entity: 'note:42',
        content: 'tombstone-2',
        kind: MutationKind.delete,
      );

      network.isOnline = true;
      await cache.processPendingMutations();

      expect(backend.sendLog, ['note:42#tombstone-2@1']);
      expect(await h1.outcome, isA<MutationSuperseded<String>>());
      expect(await h2.outcome, isA<MutationSuccess<String>>());
    });
  });

  test(
      'the survivor inherits the victim seq slot: cross-entity order '
      'preserved', () async {
    network.isOnline = false;
    await cache.set(key: 'notes', value: 'v');
    await edit(entity: 'note:42', content: 'E-first');
    await edit(entity: 'note:7', content: 'F');
    await edit(entity: 'note:42', content: 'E-final');

    network.isOnline = true;
    await cache.processPendingMutations();

    expect(
        backend.sendLog,
        [
          'note:42#E-final@1',
          'note:7#F@1',
        ],
        reason: "entity E's write keeps its original position relative to "
            "entity F's — coalescing replaces content, never reorders entities");
  });

  test(
      'in-flight mutations are exempt: the newer edit queues behind and '
      'is rebased on the confirmed value', () async {
    await cache.set(key: 'notes', value: 'v');
    final gate = Completer<void>();
    final ctxs = <MutationSendContext<String>>[];
    final hAFuture = cache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'A-optimistic',
        send: (ctx) async {
          await gate.future;
          ctxs.add(ctx);
          return MutationVerdict.applied('A-server');
        },
      ),
    );

    // Wait until A is actually in flight (syncing), then coalesce-attempt.
    while (cache.pendingMutationsSnapshot.isEmpty ||
        cache.pendingMutationsSnapshot.first.status !=
            PendingMutationStatus.syncing) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final hC = await cache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (current) => '$current+C',
        send: (ctx) async {
          ctxs.add(ctx);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );

    expect(observer.events.where((e) => e.startsWith('superseded:')), isEmpty,
        reason: 'an in-flight mutation cannot be retracted');

    gate.complete();
    final hA = await hAFuture;
    expect(await hA.outcome, isA<MutationSuccess<String>>());
    expect(await hC.outcome, isA<MutationSuccess<String>>());

    expect(ctxs, hasLength(2));
    expect(ctxs[0].value, 'A-optimistic');
    expect(ctxs[1].value, 'A-server+C',
        reason: 'the queued edit is rebased on the confirmed value by the '
            'existing same-cache-key rule');
  });

  test(
      'a retrying mutation is replaceable: coalescing cancels a doomed '
      'retry', () async {
    await cache.set(key: 'notes', value: 'v');
    final retried = Completer<void>();
    final observer2 = _RetryProbe(notifyFn: retried.complete);
    cache.addObserver(observer2);

    var aSends = 0;
    unawaited(cache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'A-optimistic',
        send: (ctx) async {
          aSends++;
          throw Exception('flaky');
        },
      ),
    ));
    await retried.future.timeout(const Duration(seconds: 2));

    final hC = await cache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'C-content',
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );

    expect(await hC.outcome, isA<MutationSuccess<String>>());
    expect(aSends, 1,
        reason: 'the sleeping retry never fires — the survivor replaced it');
    expect(await outbox.loadAll(), isEmpty);
  });

  test(
      'crash window converges against an UNCONDITIONED backend: two '
      'same-entity records replay stale-first and the fresh one wins',
      () async {
    await cache.set(key: 'notes', value: 'row-v1');
    final now = DateTime.now();
    // Post-crash disk state produced by the crash-safe supersede ordering: the survivor was
    // saved (inheriting the victim's seq) before the victim's delete
    // landed — both on disk, same seq, victim queuedAt older.
    await outbox.save(PendingMutationRecord(
      id: 'mut_1',
      key: 'notes',
      seq: 1,
      payload: const {},
      queuedAt: now.subtract(const Duration(seconds: 2)),
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      optimisticSnapshot: 'stale',
      operationId: 'op-stale',
    ));
    await outbox.save(PendingMutationRecord(
      id: 'mut_2',
      key: 'notes',
      seq: 1,
      payload: const {},
      queuedAt: now,
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      optimisticSnapshot: 'fresh',
      operationId: 'op-fresh',
    ));

    final recoveryCache = Syncache<String>(
      store: store,
      outbox: outbox,
      observers: [observer],
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    final restored = await recoveryCache.recoverPendingMutations((record) {
      return Future.value(Mutation<String>(
        apply: (_) => record.optimisticSnapshot as String,
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ));
    });
    await pumpEventQueue();

    expect(restored, 2,
        reason: 'recovery is a faithful replay — it never re-coalesces');
    expect(backend.sendLog, ['note:42#stale@1', 'note:42#fresh@1'],
        reason: 'composite (seq, queuedAt, id) order: stale first, so the '
            'pair converges on the survivor');
    expect(backend.contentOf('note:42'), 'fresh');
  });

  test(
      'crash window against a preconditioned backend: the stale replay '
      'bumps the version and the survivor fails LOUDLY — never silently '
      'loses the newest edit', () async {
    await cache.set(key: 'notes', value: 'row-v1');
    // The row exists at version 1 — every queued write embeds that base.
    backend.seed('note:42', 'row-v1', 1);
    final now = DateTime.now();
    // Same post-crash disk state as the unconditioned test above.
    await outbox.save(PendingMutationRecord(
      id: 'mut_1',
      key: 'notes',
      seq: 1,
      payload: const {},
      queuedAt: now.subtract(const Duration(seconds: 2)),
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      optimisticSnapshot: 'stale',
      operationId: 'op-stale',
    ));
    await outbox.save(PendingMutationRecord(
      id: 'mut_2',
      key: 'notes',
      seq: 1,
      payload: const {},
      queuedAt: now,
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      optimisticSnapshot: 'fresh',
      operationId: 'op-fresh',
    ));

    final recoveryCache = Syncache<String>(
      store: store,
      outbox: outbox,
      observers: [observer],
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
      mutationRetry: MutationRetryConfig(
        maxAttempts: 2,
        delay: (_) => const Duration(milliseconds: 5),
      ),
    );
    final restored = await recoveryCache.recoverPendingMutations((record) {
      return Future.value(Mutation<String>(
        apply: (_) => record.optimisticSnapshot as String,
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ));
    });
    await pumpEventQueue();

    expect(restored, 2);
    // Replay order is unchanged — stale first.
    expect(backend.sendLog.first, 'note:42#stale@1');
    expect(backend.contentOf('note:42'), 'stale',
        reason: 'the stale replay was accepted against the precondition '
            'and bumped the row version');
    expect(
      backend.sendLog.toSet().contains('note:42#fresh@1'),
      isTrue,
      reason: 'every survivor attempt carries its own (now stale) base '
          'version and is rejected with 409',
    );

    // Wait out the survivor's retry budget (maxAttempts: 2, 5ms delays).
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!observer.events.any((e) => e.startsWith('exhausted:notes')) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(observer.events.firstWhere((e) => e.startsWith('exhausted:notes')),
        'exhausted:notes:3',
        reason: 'initial attempt + 2 retries — the honest contract for '
            'this backend class: the survivor fails LOUDLY '
            '(onMutationRetryExhausted / MutationFailure) instead of the '
            'queue silently claiming success while the server holds '
            'stale data');
    expect(backend.sendLog, hasLength(4),
        reason: '1 stale + 3 survivor attempts, then the budget stops');
    expect(await outbox.loadAll(), isEmpty,
        reason: 'a terminally failed mutation leaves no durable record — '
            'the failure surfaces through the outcome, not a silent loss');
  });

  test(
      'crash-safe-ordering durability: a supersede whose survivor save FAILS keeps the '
      'victim record — a crash then replays the older intent instead of '
      'losing both', () async {
    final flaky = FlakyOutbox(2); // second save (the survivor's) throws
    final probe = CoalescingObserver();
    await cache.set(key: 'notes', value: 'v');
    final victimCache = Syncache<String>(
      store: store,
      network: network,
      outbox: flaky,
      observers: [probe],
    );
    network.isOnline = false;
    // First save lands (no victim): the edit is durable.
    await victimCache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      optimisticSnapshot: 'edit1',
      mutation: Mutation<String>(
        apply: (_) => 'edit1',
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ),
    );
    expect(await flaky.loadAll(), hasLength(1));

    // The superseding edit's save fails — reported via onOutboxError.
    await victimCache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      optimisticSnapshot: 'edit2',
      mutation: Mutation<String>(
        apply: (_) => 'edit2',
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ),
    );
    expect(probe.outboxErrors, hasLength(1));

    // THE headline: the victim's record survived — deleting it before the
    // survivor's save landed would lose both intents on a crash.
    final durable = await flaky.loadAll();
    expect(durable.map((r) => r.optimisticSnapshot), ['edit1'],
        reason: 'the pre-branch behavior: the older intent still replays');

    // And it actually does replay after the crash.
    final recovered = Syncache<String>(
      store: store,
      network: network,
      outbox: flaky,
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    network.isOnline = true;
    final restored = await recovered.recoverPendingMutations((record) {
      return Future.value(Mutation<String>(
        apply: (_) => record.optimisticSnapshot as String,
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ));
    });
    expect(restored, 1);
  });

  test(
      'a fresh mutation coalesces with a replayed record under the same '
      'rules', () async {
    network.isOnline = false;
    await cache.set(key: 'notes', value: 'v');
    await edit(entity: 'note:42', content: 'editA');

    // Simulate process death: a fresh offline Syncache over the same
    // outbox recovers the record (no flush while offline).
    final second = Syncache<String>(
      store: store,
      network: network,
      outbox: outbox,
      observers: [observer],
      decodeOptimisticSnapshot: (snapshot) => snapshot as String,
    );
    final restored = await second.recoverPendingMutations((record) {
      return Future.value(Mutation<String>(
        apply: (_) => record.optimisticSnapshot as String,
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ));
    });
    expect(restored, 1);

    // A fresh edit for the same entity replaces the replayed one.
    await second.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'editB',
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );
    expect(await outbox.loadAll(), hasLength(1),
        reason: 'the replayed record was superseded and deleted');

    network.isOnline = true;
    await second.processPendingMutations();
    expect(backend.sendLog, ['note:42#editB@1']);
  });

  test(
      'a record carrying entityKey without mutationKind is malformed: '
      'loud replay failure, record stays', () async {
    await outbox.save(PendingMutationRecord(
      id: 'mut_bad',
      key: 'notes',
      seq: 1,
      payload: const {},
      queuedAt: DateTime.now(),
      entityKey: 'note:42',
      // mutationKind missing on purpose.
    ));

    final restored = await cache.recoverPendingMutations((record) {
      return Future.value(Mutation<String>(
        apply: (_) => 'x',
        send: (ctx) async => MutationVerdict.applied(ctx.value),
      ));
    });

    expect(restored, 0);
    expect(observer.replayFailures, hasLength(1));
    expect(observer.replayFailures.single.$1.id, 'mut_bad');
    expect(await outbox.loadAll(), hasLength(1),
        reason: 'never dropped silently');
  });

  test('entityKey and mutationKind must be provided together', () async {
    await cache.set(key: 'notes', value: 'v');
    final mutation = Mutation<String>(
      apply: (_) => 'x',
      send: (ctx) async => MutationVerdict.applied(ctx.value),
    );
    await expectLater(
      cache.mutate(key: 'notes', entityKey: 'note:42', mutation: mutation),
      throwsStateError,
    );
    await expectLater(
      cache.mutate(
        key: 'notes',
        mutationKind: MutationKind.upsert,
        mutation: mutation,
      ),
      throwsStateError,
    );
  });

  test('the send context carries the coalescing axis', () async {
    network.isOnline = false;
    await cache.set(key: 'notes', value: 'v');
    final ctxs = <MutationSendContext<String>>[];
    await edit(
      entity: 'note:42',
      content: 'edit1',
      onSend: ctxs.add,
    );
    network.isOnline = true;
    await cache.processPendingMutations();

    expect(ctxs, hasLength(1));
    expect(ctxs.single.entityKey, 'note:42');
    expect(ctxs.single.mutationKind, MutationKind.upsert);
  });

  test('keyed coalescing works without an outbox (queue-level behavior)',
      () async {
    network.isOnline = false;
    final memoryCache = Syncache<String>(
      store: store,
      network: network,
      observers: [observer],
    );
    await memoryCache.set(key: 'notes', value: 'v');
    final h1 = await memoryCache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'edit1',
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );
    final h2 = await memoryCache.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'edit2',
        send: (ctx) async {
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );

    // Offline start means edit1 never sent; edit2 supersedes it in memory.
    // Coming back online flushes exactly the survivor.
    network.isOnline = true;
    await memoryCache.processPendingMutations();
    expect(await h1.outcome, isA<MutationSuperseded<String>>());
    expect(await h2.outcome, isA<MutationSuccess<String>>());
    expect(backend.sendLog, ['note:42#edit2@1']);
  });

  test(
      'superseding performs no store write — the cache already reflects '
      'the survivor', () async {
    network.isOnline = false;
    await cache.set(key: 'notes', value: 'v');
    final writes = <String>[];
    cache.addObserver(_StoreWriteProbe(() => writes.add('w')));
    await edit(entity: 'note:42', content: 'edit1');
    final writesAfterEdit1 = writes.length; // edit1's optimistic apply
    await edit(entity: 'note:42', content: 'edit2');

    expect(writes.length, writesAfterEdit1 + 1,
        reason: 'edit2 adds exactly its own optimistic apply — the '
            'supersede itself adds none');
    expect(
      observer.events.any((e) => e.startsWith('superseded:notes:by:')),
      isTrue,
      reason: 'precondition: the supersede ran between the two applies',
    );

    network.isOnline = true;
    await cache.processPendingMutations();
    expect(writes.length, writesAfterEdit1 + 2,
        reason: '+1 from settleConfirmed writing the server-confirmed '
            'value — and nothing else');
    expect((await store.read('notes'))!.value, 'edit2');
  });

  test('ScopedSyncache passes the entity key through unscoped', () async {
    network.isOnline = false;
    await cache.set(key: 'workspace:1:notes', value: 'v');
    final scoped = cache.scoped('workspace:1');
    final ctxs = <MutationSendContext<String>>[];
    await scoped.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'edit1',
        send: (ctx) async {
          ctxs.add(ctx);
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );
    await scoped.mutate(
      key: 'notes',
      entityKey: 'note:42',
      mutationKind: MutationKind.upsert,
      mutation: Mutation<String>(
        apply: (_) => 'edit2',
        send: (ctx) async {
          ctxs.add(ctx);
          await backend.put('note:42', ctx.value, 1);
          return MutationVerdict.applied(ctx.value);
        },
      ),
    );

    network.isOnline = true;
    await cache.processPendingMutations();

    expect(backend.sendLog, ['note:42#edit2@1'],
        reason: 'scoped mutations coalesce on the raw entity key');
    expect(ctxs.every((c) => c.entityKey == 'note:42'), isTrue,
        reason: 'entity keys are backend identity — never scope-prefixed');
  });
}

/// Awaits only the enqueue, not the drain (the drain may be gated or
/// sleeping in a backoff).

class _RetryProbe extends SyncacheObserver {
  final void Function() notifyFn;
  _RetryProbe({required this.notifyFn});

  @override
  void onMutationRetry(String key, int attempt, Object error, Duration delay) =>
      notifyFn();
}

class _StoreWriteProbe extends SyncacheObserver {
  final void Function() onWrite;
  _StoreWriteProbe(this.onWrite);

  @override
  void onStore(String key) => onWrite();
}
