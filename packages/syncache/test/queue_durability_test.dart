import 'dart:async';

import 'package:syncache/syncache.dart';
import 'package:test/test.dart';

const _fast = MutationRetryConfig(maxAttempts: 2, delay: _tick);
Duration _tick(int _) => const Duration(milliseconds: 2);

Future<void> _settle([int ms = 60]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

class _Network implements Network {
  _Network();

  @override
  bool isOnline = false;
}

class _FailingStore extends MemoryStore<String> {
  int failingWrites = 0;

  @override
  Future<void> write(String key, Stored<String> entry) {
    if (failingWrites > 0) {
      failingWrites--;
      throw StateError('disk full');
    }
    return super.write(key, entry);
  }
}

class _SlowStore extends MemoryStore<String> {
  @override
  Future<Stored<String>?> read(String key) async {
    await _settle(10);
    return super.read(key);
  }

  @override
  Future<void> write(String key, Stored<String> entry) async {
    await _settle(10);
    return super.write(key, entry);
  }
}

class _Observer extends SyncacheObserver {
  int exhausted = 0;
  int replayFailures = 0;

  @override
  void onMutationRetryExhausted(String key, int attempts, Object error) =>
      exhausted++;

  @override
  void onOutboxReplayFailed(PendingMutationRecord record, Object error) =>
      replayFailures++;
}

Mutation<String> _write(
  String value,
  FutureOr<String> Function(String value) send,
) =>
    Mutation(
      apply: (_) => value,
      send: (ctx) async => MutationVerdict.applied(await send(ctx.value)),
    );

Mutation<String> _append(
  String suffix,
  FutureOr<String> Function(String value) send,
) =>
    Mutation(
      apply: (value) => '$value$suffix',
      send: (ctx) async => MutationVerdict.applied(await send(ctx.value)),
    );

PendingMutationRecord _record(
  String id, {
  String key = 'k',
  int seq = 1,
  Object? snapshot,
}) =>
    PendingMutationRecord(
      id: id,
      key: key,
      seq: seq,
      payload: {'op': id},
      queuedAt: DateTime(2026),
      optimisticSnapshot: snapshot,
    );

void main() {
  late MemoryMutationOutbox outbox;
  late _Observer observer;

  setUp(() {
    outbox = MemoryMutationOutbox();
    observer = _Observer();
  });

  Future<Syncache<String>> open({
    Store<String>? store,
    Network? network,
    MutationRetryConfig retry = _fast,
    bool durable = true,
    Object? Function(String value)? encode,
    Iterable<String> keys = const ['k'],
  }) async {
    final cache = Syncache<String>(
      store: store ?? MemoryStore<String>(),
      network: network ?? const AlwaysOnline(),
      outbox: durable ? outbox : null,
      mutationRetry: retry,
      observers: [observer],
      encodeOptimisticSnapshot: encode,
      decodeOptimisticSnapshot: (snapshot) => snapshot! as String,
    );
    addTearDown(cache.dispose);
    for (final key in keys) {
      await cache.set(key: key, value: '0');
    }
    return cache;
  }

  group('exhausted retries', () {
    test('keep a durable write, and the next flush delivers it', () async {
      final cache = await open();
      var down = true;
      var delivered = 0;
      final handle = await cache.mutate(
        key: 'k',
        mutation: _write('a', (value) {
          if (down) throw Exception('503');
          delivered++;
          return value;
        }),
      );

      expect(await handle.outcome, isA<MutationFailure<String>>());
      await _settle(10);
      expect(cache.pendingMutationsSnapshot.single.status,
          PendingMutationStatus.failed);
      expect(cache.isFlushingMutations, isFalse);
      expect(await outbox.loadAll(), hasLength(1));

      await cache.processPendingMutations();
      expect(observer.exhausted, 1, reason: 'reported once, not per flush');

      down = false;
      await cache.processPendingMutations();
      expect(delivered, 1);
      expect(cache.pendingMutationCount, 0);
      expect(await outbox.loadAll(), isEmpty);
    });

    test('hold back the same key but not other keys', () async {
      final cache = await open(keys: ['bad', 'good']);
      final sent = <String>[];
      final first = await cache.mutate(
        key: 'bad',
        mutation: _write('1', (_) => throw Exception('503')),
      );
      await cache.mutate(
        key: 'bad',
        mutation: _write('2', (value) {
          sent.add(value);
          return value;
        }),
      );
      await cache.mutate(
        key: 'good',
        mutation: _write('3', (value) {
          sent.add(value);
          return value;
        }),
      );

      await first.outcome;
      await _settle();
      expect(sent, ['3']);
      expect(cache.pendingMutationCount, 2);
    });

    test('remove the write when keepWhenExhausted is false', () async {
      final cache = await open(
        retry: const MutationRetryConfig(
          maxAttempts: 0,
          keepWhenExhausted: false,
        ),
      );
      final handle = await cache.mutate(
        key: 'k',
        mutation: _write('a', (_) => throw Exception('503')),
      );
      await handle.outcome;
      await _settle(10);
      expect(cache.pendingMutationCount, 0);
      expect(await outbox.loadAll(), isEmpty);
    });

    test('non-retryable errors still remove the write', () async {
      final cache =
          await open(retry: MutationRetryConfig(retryIf: (_) => false));
      final handle = await cache.mutate(
        key: 'k',
        mutation: _write('a', (_) => throw Exception('400')),
      );
      expect(await handle.outcome, isA<MutationFailure<String>>());
      await _settle(10);
      expect(await outbox.loadAll(), isEmpty);
    });
  });

  test('a store failure after a successful send does not resend', () async {
    final store = _FailingStore();
    final cache = await open(store: store, durable: false);
    var sends = 0;
    final handle = await cache.mutate(
      key: 'k',
      mutation: _write('a', (value) {
        sends++;
        store.failingWrites = 1;
        return value;
      }),
    );
    expect(await handle.outcome, isA<MutationSuccess<String>>());
    await _settle();
    expect(sends, 1);
    expect(cache.pendingMutationCount, 0);
  });

  test('mutate() with an outbox does not wait for the server', () async {
    final cache = await open();
    final gate = Completer<String>();
    final handle = await cache
        .mutate(key: 'k', mutation: _write('a', (_) => gate.future))
        .timeout(const Duration(seconds: 1));
    expect(handle.isSettled, isFalse);
    expect(await outbox.loadAll(), hasLength(1));
    gate.complete('a');
    expect(await handle.outcome, isA<MutationSuccess<String>>());
  });

  test('throwing retry callbacks do not stop the queue', () async {
    final cache = await open(
      durable: false,
      keys: ['a', 'b'],
      retry: MutationRetryConfig(
        maxAttempts: 0,
        retryIf: (_) => throw StateError('bad predicate'),
        delay: (_) => throw StateError('bad delay'),
      ),
    );
    final first = await cache.mutate(
      key: 'a',
      mutation: _write('1', (_) => throw Exception('x')),
    );
    expect(await first.outcome, isA<MutationFailure<String>>());
    final second = await cache.mutate(
      key: 'b',
      mutation: _write('2', (value) => value),
    );
    expect(await second.outcome, isA<MutationSuccess<String>>());
  });

  test('ids do not collide with records of an earlier run', () async {
    final cache = await open(network: _Network());
    for (var i = 1; i <= 50; i++) {
      await outbox.save(_record('mut_$i', key: 'gone'));
    }
    await cache.recoverPendingMutations((_) async => _write('a', (v) => v));
    expect(observer.replayFailures, 50);
    await cache.mutate(key: 'k', mutation: _write('a', (v) => v));
    final records = await outbox.loadAll();
    expect(records, hasLength(51));
    expect(records.last.key, 'k', reason: 'new writes replay last');
  });

  test('a write enqueued before recovery stays behind older records', () async {
    await outbox.save(_record('old', seq: 7, snapshot: 'old'));
    final network = _Network();
    final cache = await open(network: network);
    final sent = <String>[];
    Mutation<String> track(String value) => _write(value, (v) {
          sent.add(v);
          return v;
        });
    await cache.mutate(key: 'k', mutation: track('new'));
    await cache.recoverPendingMutations((_) async => track('old'));
    expect((await outbox.loadAll()).map((r) => r.payload['op']), ['old', null]);

    network.isOnline = true;
    await cache.processPendingMutations();
    expect(sent, ['old', 'new']);
    expect((await cache.store.read('k'))!.value, 'new');
  });

  test('cleanup keeps entries that pending writes still need', () async {
    final cache = await open(network: _Network());
    await cache.set(
      key: 'k',
      value: '0',
      ttl: const Duration(milliseconds: 1),
    );
    await cache.mutate(key: 'k', mutation: _write('a', (v) => v));
    await _settle(10);
    expect(await cache.cleanup(), 0);
    expect(await cache.store.read('k'), isNotNull);
  });

  test('a record with a snapshot replays without its cache entry', () async {
    await outbox.save(_record('old', snapshot: 'exact'));
    final cache = await open(keys: const []);
    final sent = <String>[];
    final recovered = await cache.recoverPendingMutations(
      (_) async => _append('!', (value) {
        sent.add(value);
        return value;
      }),
    );
    await _settle(10);
    expect(recovered, 1);
    expect(sent, ['exact']);
  });

  test('encodeOptimisticSnapshot persists the value apply produced', () async {
    final cache = await open(network: _Network(), encode: (value) => value);
    await cache.mutate(key: 'k', mutation: _append('A', (v) => v));
    await cache.mutate(
      key: 'k',
      mutation: _append('B', (v) => v),
      optimisticSnapshot: 'explicit',
    );
    expect((await outbox.loadAll()).map((r) => r.optimisticSnapshot),
        ['0A', 'explicit']);
  });

  test('clearScopeMutations also deletes records never recovered', () async {
    await outbox.save(_record('old', key: 'A:gone'));
    await outbox.save(_record('other', key: 'B:kept'));
    final cache = await open(network: _Network());
    expect(await cache.clearScopeMutations('A'), 1);
    expect((await outbox.loadAll()).map((r) => r.key), ['B:kept']);
  });

  test('a scope reset during recovery is not undone by it', () async {
    await outbox.save(_record('old', key: 'A:k', snapshot: 'x'));
    final cache = await open();
    final gate = Completer<void>();
    var sends = 0;
    final recovery = cache.recoverPendingMutations((_) async {
      await gate.future;
      return _write('x', (value) {
        sends++;
        return value;
      });
    });
    await _settle(5);
    await cache.clearScopeMutations('A');
    gate.complete();
    expect(await recovery, 0);
    await _settle(5);
    expect(sends, 0);
  });

  test('recovering twice does not send twice', () async {
    final network = _Network();
    final cache = await open(network: network);
    var sends = 0;
    Mutation<String> count() => _write('a', (value) {
          sends++;
          return value;
        });
    await cache.mutate(key: 'k', mutation: count());
    await Future.wait([
      cache.recoverPendingMutations((_) async => count()),
      cache.recoverPendingMutations((_) async => count()),
    ]);
    network.isOnline = true;
    await cache.processPendingMutations();
    expect(sends, 1);
  });

  test('an edit made while another one settles builds on its result', () async {
    final cache = await open(store: _SlowStore(), durable: false);
    final gate = Completer<void>();
    final sent = <String>[];
    final first = await cache.mutate(
      key: 'k',
      mutation: _append('A', (value) async {
        await gate.future;
        return 'S$value';
      }),
    );
    gate.complete();
    await _settle(4);
    final second = await cache.mutate(
      key: 'k',
      mutation: _append('B', (value) {
        sent.add(value);
        return value;
      }),
    );
    await first.outcome;
    await second.outcome;
    expect(sent, ['S0AB']);
    expect((await cache.store.read('k'))!.value, 'S0AB');
  });

  test('parallel edits of one key are all visible at once', () async {
    final cache = await open(store: _SlowStore(), network: _Network());
    await Future.wait([
      for (final suffix in ['A', 'B', 'C', 'D'])
        cache.mutate(key: 'k', mutation: _append(suffix, (v) => v)),
    ]);
    expect((await cache.store.read('k'))!.value, '0ABCD');
  });

  test('disposing during a background refetch raises no error', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final cache = await open(durable: false, keys: ['k', 'x', 'y']);
      final gate = Completer<String>();
      for (final key in ['x', 'y']) {
        cache.watch(key: key, fetch: (_) => gate.future).listen((_) {});
      }
      await _settle(10);
      final handle = await cache.mutate(
        key: 'k',
        invalidates: ['x', 'y'],
        mutation: _write('a', (value) => value),
      );
      await handle.outcome;
      cache.dispose();
      gate.complete('late');
      await _settle(10);
    }, (error, _) => errors.add(error));
    expect(errors, isEmpty);
  });

  test('the record is gone before invalidated watchers refetch', () async {
    final cache = await open(keys: ['k', 'list']);
    final gate = Completer<String>();
    final subscription =
        cache.watch(key: 'list', fetch: (_) => gate.future).listen((_) {});
    addTearDown(subscription.cancel);
    await _settle(10);
    final handle = await cache.mutate(
      key: 'k',
      invalidates: ['list'],
      mutation: _write('a', (value) => value),
    );
    await handle.outcome.timeout(const Duration(seconds: 1));
    expect(await outbox.loadAll(), isEmpty);
    expect(cache.pendingMutationCount, 0);
    gate.complete('fresh');
  });

  test('a superseding write also performs the replaced invalidations',
      () async {
    final network = _Network();
    final cache = await open(network: network, keys: ['k', 'x', 'y']);
    Future<void> edit(String value, String invalidates) => cache.mutate(
          key: 'k',
          mutation: _write(value, (v) => v),
          entityKey: 'e',
          mutationKind: MutationKind.upsert,
          invalidates: [invalidates],
        );
    await edit('a', 'x');
    await edit('b', 'y');
    network.isOnline = true;
    await cache.processPendingMutations();
    expect(await cache.store.read('x'), isNull);
    expect(await cache.store.read('y'), isNull);
  });

  group('invalidations after a restart', () {
    Future<void> restartAndFlush(MemoryStore<String> store) async {
      final cache = Syncache<String>(store: store, outbox: outbox);
      addTearDown(cache.dispose);
      await cache.recoverPendingMutations((_) async => _write('a', (v) => v));
      await _settle();
      expect(cache.pendingMutationCount, 0);
    }

    test('keys, patterns, and tags are still invalidated', () async {
      final store = MemoryStore<String>();
      final cache = await open(
        store: store,
        network: _Network(),
        keys: ['k', 'list:1', 'list:2', 'other'],
      );
      await store.writeWithTags(
        'tagged',
        Stored(
          value: '0',
          meta: Metadata(version: 1, storedAt: DateTime.now()),
        ),
        ['t'],
      );
      await cache.mutate(
        key: 'k',
        mutation: _write('a', (v) => v),
        invalidates: ['list:*'],
        invalidateTags: ['t'],
      );
      cache.dispose();

      await restartAndFlush(store);
      expect((await store.keys())..sort(), ['k', 'other']);
    });

    test('a scoped cache invalidates its own keys only', () async {
      final store = MemoryStore<String>();
      final cache = await open(
        store: store,
        network: _Network(),
        keys: ['a:k', 'a:list', 'b:list', 'list'],
      );
      await cache.scoped('a').mutate(
        key: 'k',
        mutation: _write('a', (v) => v),
        invalidates: ['list'],
      );
      cache.dispose();

      await restartAndFlush(store);
      expect((await store.keys())..sort(), ['a:k', 'b:list', 'list']);
    });

    test('a superseding write keeps the replaced invalidations', () async {
      final store = MemoryStore<String>();
      final cache = await open(
        store: store,
        network: _Network(),
        keys: ['k', 'x', 'y'],
      );
      for (final key in ['x', 'y']) {
        await cache.mutate(
          key: 'k',
          mutation: _write('a', (v) => v),
          entityKey: 'e',
          mutationKind: MutationKind.upsert,
          invalidates: [key],
        );
      }
      cache.dispose();
      expect((await outbox.loadAll()).single.invalidates, ['x', 'y']);

      await restartAndFlush(store);
      expect(await store.keys(), ['k']);
    });

    test('records without them stay null', () async {
      final cache = await open(network: _Network());
      await cache.mutate(
        key: 'k',
        mutation: _write('a', (v) => v),
        invalidates: [],
      );
      final record = (await outbox.loadAll()).single;
      expect(record.invalidates, isNull);
      expect(record.invalidateTags, isNull);
    });
  });

  test('removing a mutation that waits for a retry frees the queue', () async {
    final cache = await open(
      durable: false,
      keys: ['a', 'b'],
      retry: MutationRetryConfig(delay: (_) => const Duration(minutes: 5)),
    );
    await cache.mutate(
      key: 'a',
      mutation: _write('1', (_) => throw Exception('x')),
    );
    final second = await cache.mutate(
      key: 'b',
      mutation: _write('2', (value) => value),
    );
    await _settle(10);
    cache.removePendingMutation(cache.pendingMutationsSnapshot.first.id);
    expect(await second.outcome.timeout(const Duration(seconds: 1)),
        isA<MutationSuccess<String>>());
  });

  test('default backoffs are capped', () {
    expect(MutationRetryConfig.defaultDelay(3), const Duration(seconds: 8));
    expect(MutationRetryConfig.defaultDelay(80), const Duration(minutes: 5));
    expect(RetryConfig.defaultDelay(3), const Duration(milliseconds: 1600));
    expect(RetryConfig.defaultDelay(80), const Duration(seconds: 30));
  });
}
