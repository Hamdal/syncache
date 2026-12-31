import 'dart:async';

import 'package:syncache/syncache.dart';
import 'package:test/test.dart';

Future<void> _settle([int ms = 10]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

/// A store that can neither match nor enumerate keys.
class _PlainStore implements Store<String> {
  final _inner = MemoryStore<String>();

  @override
  Future<void> write(String key, Stored<String> entry) =>
      _inner.write(key, entry);
  @override
  Future<Stored<String>?> read(String key) => _inner.read(key);
  @override
  Future<void> delete(String key) => _inner.delete(key);
  @override
  Future<void> clear() => _inner.clear();
}

Mutation<String> _edit(Future<MutationVerdict<String>> Function() send) =>
    Mutation(apply: (_) => 'edit', send: (_) => send());

void main() {
  late Syncache<String> cache;
  late Completer<String> response;

  setUp(() {
    cache = Syncache<String>(store: MemoryStore<String>());
    response = Completer<String>();
  });
  tearDown(() => cache.dispose());

  Future<String?> stored(String key) async =>
      (await cache.store.read(key))?.value;

  Future<String> refresh({CancellationToken? cancel}) => cache.get(
        key: 'k',
        policy: Policy.refresh,
        cancel: cancel,
        fetch: (_) => response.future,
      );

  group('a response older than the cache', () {
    test('does not replace a pending edit', () async {
      await cache.set(key: 'k', value: 'old');
      final fetch = refresh();
      await _settle();
      final send = Completer<MutationVerdict<String>>();
      await cache.mutate(key: 'k', mutation: _edit(() => send.future));
      response.complete('old');
      expect(await fetch, 'edit');
      expect(await stored('k'), 'edit');
      send.complete(MutationVerdict.applied('edit'));
    });

    test('does not replace a confirmed edit', () async {
      await cache.set(key: 'k', value: 'old');
      final fetch = refresh();
      await _settle();
      final handle = await cache.mutate(
        key: 'k',
        mutation: _edit(() async => MutationVerdict.applied('confirmed')),
      );
      await handle.outcome;
      response.complete('old');
      await fetch;
      expect(await stored('k'), 'confirmed');
    });

    test('does not bring back a cleared scope', () async {
      final fetch = cache.scoped('A').get(
            key: 'me',
            fetch: (_) => response.future,
          );
      await _settle();
      await cache.clearScope('A');
      response.complete('private');
      expect(await fetch, 'private', reason: 'the caller still gets it');
      expect(await stored('A:me'), isNull);
    });

    test('is not joined by a request made after the invalidation', () async {
      final fetch = refresh();
      await _settle();
      await cache.invalidate('k');
      final later = await cache.get(key: 'k', fetch: (_) async => 'new');
      response.complete('old');
      await fetch;
      expect(later, 'new');
      expect(await stored('k'), 'new');
    });
  });

  test('a fetch made while an edit is pending keeps the edit visible',
      () async {
    await cache.set(key: 'k', value: 'old');
    final send = Completer<MutationVerdict<String>>();
    await cache.mutate(
      key: 'k',
      mutation: Mutation(apply: (v) => '$v+edit', send: (_) => send.future),
    );
    response.complete('new');
    expect(await refresh(), 'new+edit');
    send.complete(MutationVerdict.applied('done'));
  });

  group('server validators', () {
    Future<FetchResult<String>> conditional(SyncacheRequest request) async =>
        request.headers['If-None-Match'] == 'v1'
            ? FetchResult.notModified()
            : FetchResult.data('server', etag: 'v1');
    Future<String> load() => cache.getConditional(
          key: 'k',
          policy: Policy.refresh,
          fetch: conditional,
        );

    test('a 304 does not confirm a rejected edit', () async {
      await load();
      final handle = await cache.mutate(
        key: 'k',
        mutation: _edit(() async => MutationVerdict.rejected('422')),
      );
      await handle.outcome;
      expect(await load(), 'server');
    });

    test('a 304 does not confirm an edit merged into a fetch', () async {
      await load();
      final send = Completer<MutationVerdict<String>>();
      final handle =
          await cache.mutate(key: 'k', mutation: _edit(() => send.future));
      expect(await load(), 'edit');
      send.complete(MutationVerdict.rejected('422'));
      await handle.outcome;
      expect(await load(), 'server');
    });

    test('a 304 does not confirm a value written by set', () async {
      await load();
      await cache.set(key: 'k', value: 'local');
      expect(await load(), 'server');
    });
  });

  group('cancellation', () {
    test('only affects the caller that cancelled', () async {
      final token = CancellationToken();
      final cancelled = expectLater(
        refresh(cancel: token),
        throwsA(isA<CancelledException>()),
      );
      final other = refresh();
      await _settle();
      token.cancel();
      await cancelled;
      response.complete('value');
      expect(await other, 'value');
      expect((await cache.stats).fetchesCancelled, 0);
    });

    test('stops the request once every caller cancelled, counted once',
        () async {
      final tokens = [CancellationToken(), CancellationToken()];
      final waits = [
        for (final token in tokens)
          expectLater(
            refresh(cancel: token),
            throwsA(isA<CancelledException>()),
          ),
      ];
      await _settle();
      for (final token in tokens) {
        token.cancel();
      }
      await Future.wait(waits);
      response.complete('late');
      await _settle();
      expect(await stored('k'), isNull);
      expect((await cache.stats).fetchesCancelled, 1);
    });

    test('listeners may unregister while the token cancels', () {
      final token = CancellationToken();
      var calls = 0;
      void second() => calls++;
      token
        ..onCancel(() => token.removeOnCancel(second))
        ..onCancel(second);
      expect(token.cancel, returnsNormally);
      expect(calls, 1);
    });
  });

  group('scopes', () {
    test('glob characters in a scope name match literally', () async {
      for (final key in ['u?:k', 'u1:k', '*:k']) {
        await cache.set(key: key, value: key);
      }
      await cache.clearScope('u?');
      expect(await stored('u?:k'), isNull);
      expect(await stored('u1:k'), 'u1:k');
      await cache.scoped('*').invalidatePattern('*');
      expect(await stored('*:k'), isNull);
      expect(await stored('u1:k'), 'u1:k');
    });

    test('clearScope refuses a store that cannot find the keys', () {
      final plain = Syncache<String>(store: _PlainStore());
      expect(plain.clearScope('A'), throwsUnsupportedError);
    });
  });

  group('query keys', () {
    test('values cannot imitate other parameters', () {
      final tricky = QueryKey('s', {'q': 'x&role=admin'});
      final plain = QueryKey('s', {'q': 'x', 'role': 'admin'});
      expect(tricky.encoded, isNot(plain.encoded));
      expect(plain.encoded, 's?q=x&role=admin', reason: 'format unchanged');
      expect(tricky.encoded.toQueryKey().params, {'q': 'x&role=admin'});
    });

    test('percent signs survive a round trip', () {
      final key = QueryKey('s', {'a=b': '100%26'});
      expect(key.encoded.toQueryKey().params, {'a=b': '100%26'});
    });
  });

  group('paginated windows', () {
    late Syncache<List<int>> lists;
    late int calls;

    setUp(() {
      lists = Syncache<List<int>>(store: MemoryStore<List<int>>());
      calls = 0;
    });

    PaginatedCache<int> open({String key = 'feed', int? maxItems}) {
      final paged = PaginatedCache<int>(
        cache: lists,
        key: key,
        firstPageKey: 1,
        maxItems: maxItems,
        fetchPage: (pageKey) async {
          calls++;
          final start = ((pageKey! as int) - 1) * 3;
          return PageResult(
            [start, start + 1, start + 2],
            nextPageKey: (pageKey as int) + 1,
          );
        },
      );
      addTearDown(paged.dispose);
      return paged;
    }

    test('continue after the retained tail when refreshed', () async {
      final paged = open();
      for (var i = 0; i < 3; i++) {
        await paged.loadMore();
      }
      await paged.refresh();
      await paged.loadMore();
      expect(paged.state.items, List.generate(12, (i) => i));
      expect(calls, 5);
    });

    test('keep the refreshed page when the window is full', () async {
      final paged = open(maxItems: 6);
      for (var i = 0; i < 3; i++) {
        await paged.loadMore();
      }
      await paged.refresh();
      expect(paged.state.items, [0, 1, 2, 3, 4, 5]);
      await paged.loadMore();
      expect(paged.state.items.toSet(), hasLength(6));
    });

    test('stay empty after clearScope(refetchWatchers: false)', () async {
      final paged = open(key: 'A:feed');
      await paged.loadMore();
      await lists.clearScope('A', refetchWatchers: false);
      await _settle();
      expect(await lists.store.read('A:feed'), isNull);
      expect(paged.state.items, isEmpty);
      expect(calls, 1);
    });
  });
}
