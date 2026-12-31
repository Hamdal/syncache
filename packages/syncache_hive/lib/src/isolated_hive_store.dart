import 'dart:async';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';

import 'entry_codec.dart';

/// A [HiveStore](package:syncache_hive/syncache_hive.dart) alternative for
/// boxes that several isolates use, such as an app and its background tasks.
///
/// A plain Hive box must only be open in one isolate: every isolate keeps its
/// own copy of the contents, overwrites the others' changes, and can corrupt
/// the file. This store goes through `IsolatedHive` instead, which gives all
/// isolates one shared box.
///
/// ```dart
/// // In every isolate, with hive_ce_flutter:
/// await IsolatedHive.initFlutter();
/// final store = await IsolatedHiveStore.open<User>(
///   boxName: 'users',
///   fromJson: User.fromJson,
///   toJson: (user) => user.toJson(),
/// );
/// ```
///
/// Without Flutter, pass an `isolateNameServer` to `IsolatedHive.init`;
/// isolates cannot find the shared box otherwise.
///
/// The files are compatible with `HiveStore`, but never open the same box
/// with both at the same time. Every call crosses an isolate boundary, and
/// tag lookups scan the box, so prefer `HiveStore` when only one isolate
/// needs the data.
class IsolatedHiveStore<T> implements TaggableStore<T>, IterableStore<T> {
  final IsolatedBox<Map<dynamic, dynamic>> _box;
  final EntryCodec<T> _codec;
  bool _isClosed = false;
  Future<void> _lastWrite = Future.value();

  IsolatedHiveStore._(this._box, this._codec);

  /// Opens the box named [boxName]. `IsolatedHive` must be initialized first.
  static Future<IsolatedHiveStore<T>> open<T>({
    required String boxName,
    required T Function(Map<String, dynamic> json) fromJson,
    required Map<String, dynamic> Function(T value) toJson,
  }) async {
    final box = await IsolatedHive.openBox<Map<dynamic, dynamic>>(boxName);
    return IsolatedHiveStore<T>._(box, EntryCodec<T>(fromJson, toJson));
  }

  /// Whether this store has been closed.
  bool get isClosed => _isClosed;

  /// Whether this store is open and ready for operations.
  bool get isOpen => !_isClosed && _box.isOpen;

  /// Waits for pending writes, flushes them to disk, and detaches this store.
  ///
  /// The box itself stays open: closing it would close it for every other
  /// isolate as well.
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;
    await _lastWrite;
    if (_box.isOpen) await _box.flush();
  }

  void _checkNotClosed() {
    if (_isClosed) throw StateError('IsolatedHiveStore has been closed');
  }

  /// Runs writes one after another: replacing an entry reads its tags first,
  /// and another write must not slip in between.
  Future<void> _write(Future<void> Function() operation) {
    _checkNotClosed();
    final result = _lastWrite.then((_) => operation());
    _lastWrite = result.then((_) {}, onError: (_) {});
    return result;
  }

  @override
  Future<void> write(String key, Stored<T> entry) {
    return _write(() async {
      final tags = extractTags(await _box.get(key) ?? const {});
      await _box.put(key, _codec.encode(entry, tags: tags));
    });
  }

  @override
  Future<void> writeWithTags(String key, Stored<T> entry, List<String> tags) {
    return _write(() => _box.put(key, _codec.encode(entry, tags: tags)));
  }

  @override
  Future<Stored<T>?> read(String key) async {
    _checkNotClosed();
    final data = await _box.get(key);
    if (data == null) return null;
    try {
      return _codec.decode(data);
    } catch (_) {
      // Corrupted or written by another schema: treat it as a cache miss.
      await delete(key);
      return null;
    }
  }

  @override
  Future<List<String>> getTags(String key) async {
    _checkNotClosed();
    return extractTags(await _box.get(key) ?? const {});
  }

  @override
  Future<void> delete(String key) => _write(() => _box.delete(key));

  @override
  Future<void> clear() => _write(() => _box.clear());

  @override
  Future<List<String>> keys() async {
    _checkNotClosed();
    return (await _box.keys).cast<String>().toList();
  }

  @override
  Future<void> deleteByTag(String tag) => deleteByTags([tag]);

  @override
  Future<void> deleteByTags(List<String> tags, {bool matchAll = false}) {
    return _write(() async {
      if (tags.isEmpty) return;
      await _box.deleteAll(
        await _keysWhereTags(
          (entryTags) => matchAll
              ? tags.every(entryTags.contains)
              : tags.any(entryTags.contains),
        ),
      );
    });
  }

  @override
  Future<List<String>> getKeysByTag(String tag) {
    _checkNotClosed();
    return _keysWhereTags((tags) => tags.contains(tag));
  }

  /// Scans the box; an index would miss tags written by other isolates.
  Future<List<String>> _keysWhereTags(
    bool Function(List<String> tags) test,
  ) async {
    final entries = await _box.toMap();
    return [
      for (final entry in entries.entries)
        if (test(extractTags(entry.value))) entry.key as String,
    ];
  }

  @override
  Future<void> deleteByPattern(String pattern) {
    return _write(() async => _box.deleteAll(await _matching(pattern)));
  }

  @override
  Future<List<String>> getKeysByPattern(String pattern) {
    _checkNotClosed();
    return _matching(pattern);
  }

  Future<List<String>> _matching(String pattern) async {
    final regex = globToRegExp(pattern);
    return (await _box.keys).cast<String>().where(regex.hasMatch).toList();
  }
}
