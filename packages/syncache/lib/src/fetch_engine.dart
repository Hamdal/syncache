import 'dart:async';

import 'cancellation.dart';
import 'exceptions.dart';
import 'fetcher.dart';
import 'key_lock.dart';
import 'metadata.dart';
import 'observer.dart';
import 'retry.dart';
import 'store.dart';
import 'stored.dart';

typedef StoreWriter<T> = Future<void> Function(
    String key, Stored<T> entry, List<String>? tags);

/// Re-applies pending optimistic mutations for a key on top of a value that
/// was just fetched.
typedef ValueRebaser<T> = T Function(String key, T value);

/// Tracks what happened to a key while one fetch for it was running, so a
/// response that is older than the cache never overwrites it.
class _FetchTicket {
  final String key;
  final List<String> tags;

  /// The key was written locally (set, optimistic mutation, or server
  /// confirmation) after this fetch started.
  bool superseded = false;

  /// The key was invalidated or cleared after this fetch started.
  bool removed = false;

  _FetchTicket(this.key, this.tags);
}

/// One deduplicated fetch and the callers waiting for it.
class _SharedFetch<T> {
  late final Future<T> future;
  final CancellationToken token = CancellationToken();

  /// Callers that can still cancel. The fetch itself is only cancelled when
  /// every caller has.
  int cancellableWaiters = 0;

  /// Whether a caller without a cancellation token is waiting.
  bool pinned = false;
}

/// Handles fetch operations with retry, cancellation, and request deduplication.
class FetchEngine<T> {
  final Store<T> store;
  final StoreWriter<T> writeToStore;
  final void Function(void Function(SyncacheObserver observer)) notifyObservers;
  final KeyLock lock;
  final ValueRebaser<T> rebase;
  final Map<String, _SharedFetch<T>> _inFlight = {};
  final Set<_FetchTicket> _tickets = {};

  FetchEngine({
    required this.store,
    required this.writeToStore,
    required this.notifyObservers,
    required this.lock,
    required this.rebase,
  });

  /// Fetches and stores a value with request deduplication.
  ///
  /// If there's already an in-flight request for [key], joins it. Each
  /// caller's cancellation token only affects that caller; the request is
  /// cancelled once every caller has cancelled.
  Future<T> fetchAndStore(
    String key,
    Fetcher<T> fetch,
    Duration? ttl,
    RetryConfig retry,
    CancellationToken? cancel, [
    List<String>? tags,
  ]) {
    cancel?.throwIfCancelled();

    var shared = _inFlight[key];
    if (shared == null) {
      final created = _SharedFetch<T>();
      created.future = _fetchAndStore(
        key,
        (request) async => FetchResult.data(await fetch(request)),
        ttl,
        retry,
        created.token,
        tags,
      ).whenComplete(() {
        if (identical(_inFlight[key], created)) _inFlight.remove(key);
      });
      _inFlight[key] = shared = created;
    }

    if (cancel == null) {
      shared.pinned = true;
      return shared.future;
    }
    return _waitCancellable(key, shared, cancel);
  }

  /// Fetches using ConditionalFetcher (no deduplication since result depends
  /// on cached metadata at call time).
  Future<T> fetchAndStoreConditional(
    String key,
    ConditionalFetcher<T> fetch,
    Duration? ttl,
    RetryConfig retry,
    CancellationToken? cancel, [
    List<String>? tags,
  ]) {
    cancel?.throwIfCancelled();
    return _fetchAndStore(key, fetch, ttl, retry, cancel, tags);
  }

  /// Returns the keys with an in-flight (deduplicated) fetch right now.
  ///
  /// Used by debug tooling ([SyncacheDebug]); not part of the fetch API.
  List<String> get inFlightKeys => _inFlight.keys.toList(growable: false);

  /// Records a local write to [key]: fetches already running for it must not
  /// overwrite the newer value.
  void markWritten(String key) {
    for (final ticket in _tickets) {
      if (ticket.key == key) ticket.superseded = true;
    }
  }

  /// Records the removal of every key [matches] accepts: fetches already
  /// running for those keys must not store their (older) response, and later
  /// callers start a new request instead of joining them.
  void markRemoved(bool Function(String key, List<String> tags) matches) {
    for (final ticket in _tickets) {
      if (!matches(ticket.key, ticket.tags)) continue;
      ticket.removed = true;
      _inFlight.remove(ticket.key);
    }
  }

  void clear() {
    _inFlight.clear();
  }

  Future<T> _waitCancellable(
    String key,
    _SharedFetch<T> shared,
    CancellationToken cancel,
  ) {
    final completer = Completer<T>();
    shared.cancellableWaiters++;

    void onCancel() {
      if (completer.isCompleted) return;
      shared.cancellableWaiters--;
      if (shared.cancellableWaiters == 0 && !shared.pinned) {
        // Nobody is left: cancel the request, and let the next caller start
        // a fresh one.
        if (identical(_inFlight[key], shared)) _inFlight.remove(key);
        shared.token.cancel();
      }
      completer.completeError(CancelledException(), StackTrace.current);
    }

    cancel.onCancel(onCancel);
    shared.future.then((value) {
      cancel.removeOnCancel(onCancel);
      if (!completer.isCompleted) completer.complete(value);
    }, onError: (Object error, StackTrace stackTrace) {
      cancel.removeOnCancel(onCancel);
      if (!completer.isCompleted) completer.completeError(error, stackTrace);
    });
    return completer.future;
  }

  Future<T> _fetchAndStore(
    String key,
    ConditionalFetcher<T> fetch,
    Duration? ttl,
    RetryConfig retry,
    CancellationToken? cancel,
    List<String>? tags,
  ) async {
    void reportCancelled() => notifyObservers((o) => o.onFetchCancelled(key));

    cancel?.throwIfCancelled();
    cancel?.onCancel(reportCancelled);
    final ticket = _FetchTicket(key, tags ?? const []);
    _tickets.add(ticket);
    try {
      final cached = await store.read(key);
      final result = await _fetchWithRetry(key, fetch, cached, retry, cancel);
      return await _commit(ticket, result, cached, ttl, tags);
    } finally {
      _tickets.remove(ticket);
      cancel?.removeOnCancel(reportCancelled);
    }
  }

  Future<FetchResult<T>> _fetchWithRetry(
    String key,
    ConditionalFetcher<T> fetch,
    Stored<T>? cached,
    RetryConfig retry,
    CancellationToken? cancel,
  ) async {
    final request =
        SyncacheRequest(headers: _buildConditionalHeaders(cached?.meta));

    for (var attempt = 0;; attempt++) {
      cancel?.throwIfCancelled();
      notifyObservers((o) => o.onFetchStart(key));
      final stopwatch = Stopwatch()..start();

      try {
        final result = await fetch(request);
        cancel?.throwIfCancelled();
        notifyObservers((o) => o.onFetchSuccess(key, stopwatch.elapsed));
        if (result.isNotModified && cached == null) {
          throw CacheMissForConditionalException(key);
        }
        return result;
      } on CancelledException {
        // A cancelled token already reported itself; this covers a fetch
        // function that throws the exception on its own.
        if (!(cancel?.isCancelled ?? false)) {
          notifyObservers((o) => o.onFetchCancelled(key));
        }
        rethrow;
      } catch (e, st) {
        notifyObservers((o) => o.onFetchError(key, e, st));
        cancel?.throwIfCancelled();

        if (attempt >= retry.maxAttempts || !retry.shouldRetry(e)) {
          if (retry.maxAttempts > 0) {
            notifyObservers(
                (o) => o.onRetryExhausted(key, retry.maxAttempts + 1, e));
          }
          rethrow;
        }

        final delay = retry.delay(attempt);
        notifyObservers((o) => o.onRetry(key, attempt, e, delay));
        await _delayWithCancellation(delay, cancel);
      }
    }
  }

  /// Stores a completed fetch, unless the cache moved on while it ran.
  ///
  /// Returns the value the caller should see: normally the fetched one, or
  /// the newer local value when the key was written in the meantime.
  Future<T> _commit(
    _FetchTicket ticket,
    FetchResult<T> result,
    Stored<T>? cached,
    Duration? ttl,
    List<String>? tags,
  ) {
    final key = ticket.key;
    return lock.run(key, () async {
      final fetched = result.isNotModified ? cached!.value : result.value as T;
      if (ticket.removed) return fetched;

      final current = await store.read(key);
      if (ticket.superseded && current != null) return current.value;

      final Stored<T> entry;
      if (result.isNotModified) {
        final base = current ?? cached!;
        entry = Stored<T>(
          value: base.value,
          meta: base.meta.copyWith(
            storedAt: DateTime.now(),
            ttl: ttl ?? base.meta.ttl,
          ),
        );
      } else {
        final value = rebase(key, fetched);
        // Validators describe exactly one response body: they are never
        // carried over from the previous one, nor attached to a value that
        // pending local edits have changed.
        final isServerBody = identical(value, fetched);
        entry = Stored<T>(
          value: value,
          meta: Metadata(
            version: (current?.meta.version ?? 0) + 1,
            storedAt: DateTime.now(),
            ttl: ttl,
            etag: isServerBody ? result.etag : null,
            lastModified: isServerBody ? result.lastModified : null,
          ),
        );
      }

      await writeToStore(key, entry, tags);
      if (ticket.removed) {
        // Invalidated while the write was in progress.
        await store.delete(key);
        return entry.value;
      }
      notifyObservers((o) => o.onStore(key));
      return entry.value;
    });
  }

  Future<void> _delayWithCancellation(
      Duration delay, CancellationToken? cancel) async {
    if (cancel == null) {
      await Future<void>.delayed(delay);
      return;
    }

    final completer = Completer<void>();
    final timer = Timer(delay, () {
      if (!completer.isCompleted) completer.complete();
    });
    void onCancel() {
      if (!completer.isCompleted) {
        completer.completeError(CancelledException(), StackTrace.current);
      }
    }

    cancel.onCancel(onCancel);
    try {
      await completer.future;
    } finally {
      timer.cancel();
      cancel.removeOnCancel(onCancel);
    }
  }

  Map<String, String> _buildConditionalHeaders(Metadata? meta) {
    if (meta == null) return const {};
    final headers = <String, String>{};

    if (meta.etag != null) {
      headers['If-None-Match'] = meta.etag!;
    }

    if (meta.lastModified != null) {
      headers['If-Modified-Since'] = formatHttpDate(meta.lastModified!);
    }

    return headers;
  }

  /// Formats a DateTime as HTTP date: "Wed, 21 Oct 2015 07:28:00 GMT"
  static String formatHttpDate(DateTime date) {
    final utc = date.toUtc();
    final weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
    final months = [
      'Jan',
      'Feb',
      'Mar',
      'Apr',
      'May',
      'Jun',
      'Jul',
      'Aug',
      'Sep',
      'Oct',
      'Nov',
      'Dec'
    ];
    final weekday = weekdays[utc.weekday - 1];
    final day = utc.day.toString().padLeft(2, '0');
    final month = months[utc.month - 1];
    final year = utc.year;
    final hour = utc.hour.toString().padLeft(2, '0');
    final minute = utc.minute.toString().padLeft(2, '0');
    final second = utc.second.toString().padLeft(2, '0');
    return '$weekday, $day $month $year $hour:$minute:$second GMT';
  }
}

/// Thrown when a conditional fetch returns 304 but no cached value exists.
///
/// Extends [CacheMissException] so callers can catch both cache-miss
/// variants with a single `on CacheMissException` clause.
class CacheMissForConditionalException extends CacheMissException {
  /// The key whose conditional fetch could not be satisfied.
  final String key;

  const CacheMissForConditionalException(this.key)
      : super('No cached value for key: $key');

  @override
  String toString() =>
      'CacheMissForConditionalException: No cached value for key: $key';
}
