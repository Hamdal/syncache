import 'dart:async';

/// Serializes asynchronous read-modify-write sections per cache key.
///
/// Stores are asynchronous, so "read, change, write back" can interleave
/// with another writer of the same key and lose one of the two updates.
/// Sections for different keys never wait for each other.
///
/// Not reentrant: a section must not start another one for the same key and
/// wait for it.
class KeyLock {
  final Map<String, Future<void>> _tails = {};

  /// Runs [section] once every earlier section for [key] has finished.
  Future<R> run<R>(String key, Future<R> Function() section) {
    final previous = _tails[key];
    final done = Completer<void>();
    _tails[key] = done.future;

    Future<R> guarded() async {
      try {
        return await section();
      } finally {
        if (identical(_tails[key], done.future)) unawaited(_tails.remove(key));
        done.complete();
      }
    }

    return previous == null ? guarded() : previous.then((_) => guarded());
  }
}
