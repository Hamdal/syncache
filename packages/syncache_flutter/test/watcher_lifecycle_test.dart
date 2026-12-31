import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:syncache/syncache.dart';
import 'package:syncache_flutter/syncache_flutter.dart';

class _Connectivity implements Connectivity {
  final events = StreamController<List<ConnectivityResult>>.broadcast(
    sync: true,
  );

  @override
  Future<List<ConnectivityResult>> checkConnectivity() async => [
    ConnectivityResult.wifi,
  ];

  @override
  Stream<List<ConnectivityResult>> get onConnectivityChanged => events.stream;
}

Mutation<String> _write(String value, [void Function()? onSend]) => Mutation(
  apply: (_) => value,
  send: (ctx) async {
    onSend?.call();
    return MutationVerdict.applied(ctx.value);
  },
);

Future<Syncache<String>> _cacheWithSavedWrite() async {
  final outbox = MemoryMutationOutbox();
  await outbox.save(
    PendingMutationRecord(
      id: 'saved',
      key: 'k',
      seq: 1,
      payload: const {},
      queuedAt: DateTime(2026),
      optimisticSnapshot: 'saved',
    ),
  );
  return Syncache<String>(
    store: MemoryStore<String>(),
    outbox: outbox,
    decodeOptimisticSnapshot: (snapshot) => snapshot! as String,
  );
}

typedef _Build = Widget Function(
  String cacheKey,
  Fetcher<String> fetch,
  Widget Function(BuildContext, AsyncSnapshot<String>) builder, {
  Key? key,
});

void main() {
  late SyncacheLifecycleObserver<String> observer;

  Widget scope(
    Syncache<String> cache,
    List<Widget> children, {
    LifecycleConfig config = LifecycleConfig.defaults,
  }) => Directionality(
    textDirection: TextDirection.ltr,
    child: SyncacheScope<String>(
      cache: cache,
      config: config,
      child: Column(children: children),
    ),
  );

  final widgets = <String, _Build>{
    'CacheBuilder': (cacheKey, fetch, builder, {key}) => CacheBuilder<String>(
      key: key,
      cacheKey: cacheKey,
      fetch: fetch,
      builder: builder,
    ),
    'CacheConsumer': (cacheKey, fetch, builder, {key}) => CacheConsumer<String>(
      key: key,
      cacheKey: cacheKey,
      fetch: fetch,
      builder: builder,
    ),
  };

  for (final MapEntry(key: name, value: build) in widgets.entries) {
    group(name, () {
      Widget watching(String id) => build('x', (_) async => 'v', (context, _) {
        observer = SyncacheScope.observerOf<String>(context)!;
        return const SizedBox();
      }, key: ValueKey(id));

      testWidgets('removing one of two widgets keeps the key active', (
        tester,
      ) async {
        final cache = Syncache<String>(store: MemoryStore<String>());
        await tester.pumpWidget(scope(cache, [watching('1'), watching('2')]));
        await tester.pumpAndSettle();
        await tester.pumpWidget(scope(cache, [watching('1')]));
        await tester.pumpAndSettle();
        expect(observer.watcherCount, 1);
        await tester.pumpWidget(scope(cache, [const SizedBox()]));
        expect(observer.watcherCount, 0);
      });

      testWidgets('registrations follow a replaced observer', (tester) async {
        final cache = Syncache<String>(store: MemoryStore<String>());
        await tester.pumpWidget(scope(cache, [watching('1'), watching('2')]));
        await tester.pumpAndSettle();
        final before = observer;
        const config = LifecycleConfig(refetchOnResume: false);
        await tester.pumpWidget(
          scope(cache, [watching('1'), watching('2')], config: config),
        );
        await tester.pumpAndSettle();
        expect(observer, isNot(same(before)));
        await tester.pumpWidget(scope(cache, [watching('2')], config: config));
        await tester.pumpAndSettle();
        expect(observer.watcherCount, 1);
        await tester.pumpWidget(
          scope(cache, [const SizedBox()], config: config),
        );
        expect(observer.watcherCount, 0);
      });

      testWidgets('a new cacheKey never shows the previous data', (
        tester,
      ) async {
        final cache = Syncache<String>(store: MemoryStore<String>());
        final pending = Completer<String>();
        final shown = <String?>[];
        Widget app(String cacheKey) => scope(cache, [
          build(
            cacheKey,
            (_) => cacheKey == 'a' ? Future.value('A') : pending.future,
            (context, snapshot) {
              observer = SyncacheScope.observerOf<String>(context)!;
              shown.add(snapshot.data);
              return const SizedBox();
            },
          ),
        ]);
        await tester.pumpWidget(app('a'));
        await tester.pumpAndSettle();
        expect(shown.last, 'A');
        shown.clear();

        await tester.pumpWidget(app('b'));
        await tester.pump();
        expect(shown, everyElement(isNull));
        expect(observer.copyWatchers().map((w) => w.key), ['b']);

        pending.complete('B');
        await tester.pumpAndSettle();
        expect(shown.last, 'B');
      });
    });
  }

  test('a drop shorter than the debounce still flushes mutations', () async {
    final connectivity = _Connectivity();
    final network = FlutterNetwork(
      connectivity: connectivity,
      debounceDuration: const Duration(milliseconds: 20),
    );
    await network.initialize();
    addTearDown(network.dispose);
    final cache = Syncache<String>(
      store: MemoryStore<String>(),
      network: network,
    );
    await cache.set(key: 'k', value: 'a');
    var sends = 0;

    connectivity.events.add([ConnectivityResult.none]);
    final handle = await cache.mutate(
      key: 'k',
      mutation: _write('b', () => sends++),
    );
    connectivity.events.add([ConnectivityResult.wifi]);

    await handle.outcome.timeout(const Duration(seconds: 2));
    expect(sends, 1);
  });

  testWidgets('one slow refetch does not hold up the others', (tester) async {
    final cache = Syncache<String>(store: MemoryStore<String>());
    final slow = Completer<String>();
    final observer = SyncacheLifecycleObserver<String>(
      cache: cache,
      config: const LifecycleConfig(refetchOnResumeMinDuration: Duration.zero),
    )..attach();
    addTearDown(observer.detach);
    var fetched = false;
    observer
      ..registerWatcher(
        WatcherRegistration(key: 'slow', fetch: (_) => slow.future),
      )
      ..registerWatcher(
        WatcherRegistration(
          key: 'fast',
          fetch: (_) async {
            fetched = true;
            return 'v';
          },
        ),
      )
      ..didChangeAppLifecycleState(AppLifecycleState.paused)
      ..didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump();
    expect(fetched, isTrue);
    slow.complete('v');
    await tester.pump();
  });

  testWidgets('replacing the cache replays the outbox of the new one', (
    tester,
  ) async {
    var sends = 0;
    final recovered = <int>[];
    final next = await _cacheWithSavedWrite();
    Widget app(Syncache<String> cache) => SyncacheScope<String>(
      cache: cache,
      resolvePendingMutation: (_) async => _write('saved', () => sends++),
      onRecovered: recovered.add,
      child: const SizedBox(),
    );
    await tester.pumpWidget(
      app(Syncache<String>(store: MemoryStore<String>())),
    );
    await tester.pump();
    await tester.pumpWidget(app(next));
    await tester.pumpAndSettle();
    expect(recovered, [0, 1]);
    expect(sends, 1);
  });

  testWidgets('MultiSyncacheScope replays outboxes', (tester) async {
    var sends = 0;
    int? recovered;
    final cache = await _cacheWithSavedWrite();
    await tester.pumpWidget(
      MultiSyncacheScope(
        configs: [
          SyncacheScopeConfig<String>(
            cache,
            resolvePendingMutation: (_) async => _write('saved', () => sends++),
            onRecovered: (count) => recovered = count,
          ),
        ],
        child: const SizedBox(),
      ),
    );
    await tester.pumpAndSettle();
    expect(recovered, 1);
    expect(sends, 1);
  });
}
