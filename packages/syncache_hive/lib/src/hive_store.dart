import 'dart:async';

import 'package:hive_ce/hive_ce.dart';
import 'package:syncache/syncache.dart';

import 'entry_codec.dart';

/// A Hive-backed implementation of [TaggableStore].
///
/// [HiveStore] provides persistent storage using Hive, a fast and
/// lightweight key-value database. Data persists across app restarts.
///
/// This implementation requires serialization functions to convert
/// between your data type [T] and JSON, since Hive stores data as
/// maps internally.
///
/// ## Atomicity
///
/// All operations are atomic - each cache entry (including its tags)
/// is stored as a single Hive entry, ensuring consistency even if
/// the app crashes mid-operation.
///
/// ## Thread Safety
///
/// Operations are protected against concurrent close() calls. However,
/// if multiple [HiveStore] instances are opened on the same box name,
/// closing one will affect all instances since they share the underlying
/// Hive box.
///
/// ## Pattern Syntax
///
/// Pattern matching methods (`deleteByPattern`, `getKeysByPattern`) support
/// glob-style patterns:
/// - `*` matches any number of characters (including zero)
/// - `?` matches exactly one character
///
/// Example patterns:
/// - `user:*` matches `user:1`, `user:123`, `user:`
/// - `user:?` matches `user:1`, `user:a` but not `user:12`
///
/// ## Example
///
/// ```dart
/// import 'package:hive_ce/hive_ce.dart';
/// import 'package:syncache/syncache.dart';
/// import 'package:syncache_hive/syncache_hive.dart';
///
/// // Initialize Hive (required once per app)
/// Hive.init('path/to/hive');  // or Hive.initFlutter() for Flutter
///
/// // Open a HiveStore
/// final store = await HiveStore.open<User>(
///   boxName: 'users',
///   fromJson: User.fromJson,
///   toJson: (user) => user.toJson(),
/// );
///
/// // Use with Syncache
/// final cache = Syncache<User>(store: store);
///
/// // Remember to close when done
/// await store.close();
/// ```
///
/// ## Flutter Usage
///
/// For Flutter apps, use `hive_ce_flutter` package and initialize with:
/// ```dart
/// await Hive.initFlutter();
/// ```
///
/// ## Tag index performance
///
/// Tag operations (`getKeysByTag`, `deleteByTag(s)`) are backed by an
/// in-memory secondary index (`tag → keys`) that is rebuilt lazily on the
/// first tag operation after open — a single box scan that reads only each
/// entry's `tags` field, never deserializing values — and then kept in sync
/// on every write/delete/clear. Tag lookups are therefore O(matches)
/// instead of a full box scan that deserializes every value.
///
/// Pattern operations (`deleteByPattern`, `getKeysByPattern`) remain key
/// scans but never deserialize entry values.
///
/// Example:
///
/// ```dart
/// import 'package:hive_ce/hive_ce.dart';
/// import 'package:syncache/syncache.dart';
/// import 'package:syncache_hive/syncache_hive.dart';
///
/// // Initialize Hive (required once per app)
/// Hive.init('path/to/hive');  // or Hive.initFlutter() for Flutter
///
/// // Open a HiveStore
/// final store = await HiveStore.open<User>(
///   boxName: 'users',
///   fromJson: User.fromJson,
///   toJson: (user) => user.toJson(),
/// );
///
/// // Use with Syncache
/// final cache = Syncache<User>(store: store);
///
/// // Remember to close when done
/// await store.close();
/// ```
///
/// ## Flutter Usage
///
/// For Flutter apps, use `hive_ce_flutter` package and initialize with:
/// ```dart
/// await Hive.initFlutter();
/// ```
///
/// See also:
/// - `IsolatedHiveStore` when a background isolate uses the same box
/// - [TaggableStore] for the tagging interface
/// - [IterableStore] for key enumeration (expired-entry cleanup)
/// - [Store] for the base storage interface
class HiveStore<T> implements TaggableStore<T>, IterableStore<T> {
  /// The Hive box storing cache entries (including embedded tags).
  final Box<Map<dynamic, dynamic>> _box;

  /// Converts a JSON map to the value type [T].
  final T Function(Map<String, dynamic> json) fromJson;

  /// Converts a value of type [T] to a JSON map.
  final Map<String, dynamic> Function(T value) toJson;

  late final EntryCodec<T> _codec = EntryCodec<T>(fromJson, toJson);

  /// Secondary tag index (`tag → keys`), built lazily on the first tag
  /// operation after open and kept in sync on every mutating operation.
  /// Null until first needed so opening a store and using it without tags
  /// never pays for a scan.
  Map<String, Set<String>>? _tagIndex;

  /// Tracks whether this store has been closed.
  bool _isClosed = false;

  /// Tracks the number of pending operations to prevent close during operation.
  int _pendingOperations = 0;

  /// Completer that resolves when all pending operations complete.
  /// Used by close() to wait for operations to finish.
  Completer<void>? _pendingCompleter;

  /// Creates a [HiveStore] with the given box and serialization functions.
  ///
  /// **Important:** Hive must be initialized before creating a store.
  /// Call `Hive.init(path)` or `Hive.initFlutter()` first.
  ///
  /// Prefer using [HiveStore.open] which handles box opening automatically.
  HiveStore({
    required Box<Map<dynamic, dynamic>> box,
    required this.fromJson,
    required this.toJson,
  }) : _box = box;

  /// Opens a [HiveStore] with the specified box name.
  ///
  /// **Important:** Hive must be initialized before calling this method.
  /// Call `Hive.init(path)` or `Hive.initFlutter()` first.
  ///
  /// The [fromJson] and [toJson] functions are required to serialize
  /// and deserialize your data type [T].
  ///
  /// Example:
  /// ```dart
  /// final store = await HiveStore.open<User>(
  ///   boxName: 'users',
  ///   fromJson: User.fromJson,
  ///   toJson: (user) => user.toJson(),
  /// );
  /// ```
  static Future<HiveStore<T>> open<T>({
    required String boxName,
    required T Function(Map<String, dynamic> json) fromJson,
    required Map<String, dynamic> Function(T value) toJson,
  }) async {
    final box = await Hive.openBox<Map<dynamic, dynamic>>(boxName);
    return HiveStore<T>(
      box: box,
      fromJson: fromJson,
      toJson: toJson,
    );
  }

  /// Whether this store has been closed.
  ///
  /// After closing, all operations will throw [StateError].
  bool get isClosed => _isClosed;

  /// Whether this store is open and ready for operations.
  ///
  /// Returns `false` if either:
  /// - This store instance has been closed via [close]
  /// - The underlying Hive box is not open (e.g., closed by another instance)
  bool get isOpen => !_isClosed && _box.isOpen;

  /// Checks that the store is not closed and throws [StateError] if it is.
  void _checkNotClosed() {
    if (_isClosed) {
      throw StateError('HiveStore has been closed');
    }
    if (!_box.isOpen) {
      throw StateError('HiveStore box is not open');
    }
  }

  /// Tracks the start of an operation for safe close handling.
  ///
  /// Must be paired with [_endOperation] in a try/finally block.
  void _beginOperation() {
    _checkNotClosed();
    _pendingOperations++;
  }

  /// Marks an operation as complete.
  ///
  /// If this was the last pending operation and close() is waiting,
  /// signals that close can proceed.
  void _endOperation() {
    _pendingOperations--;
    if (_pendingOperations == 0 && _pendingCompleter != null) {
      _pendingCompleter!.complete();
      _pendingCompleter = null;
    }
  }

  /// Executes an async operation with proper tracking for safe close handling.
  Future<R> _withOperation<R>(Future<R> Function() operation) async {
    _beginOperation();
    try {
      return await operation();
    } finally {
      _endOperation();
    }
  }

  /// Closes the cache box.
  ///
  /// This method waits for all pending operations to complete before closing.
  /// Call this method when you're done using the store to release resources.
  /// After closing, all operations will throw [StateError].
  ///
  /// This method is idempotent - calling it multiple times is safe.
  Future<void> close() async {
    if (_isClosed) return;
    _isClosed = true;

    // Wait for pending operations to complete
    if (_pendingOperations > 0) {
      _pendingCompleter = Completer<void>();
      await _pendingCompleter!.future;
    }

    await _box.close();
  }

  @override
  Future<void> write(String key, Stored<T> entry) {
    return _withOperation(() async {
      // Preserve tags from any existing entry: a plain write replaces the
      // value but must not detach the key from its tag groups (see the
      // TaggableStore tag lifecycle contract).
      final existingTags = extractTags(_box.get(key) ?? const {});
      final data = _codec.encode(entry, tags: existingTags);
      await _box.put(key, data);
      _indexRemove(key, existingTags);
      _indexAdd(key, existingTags);
    });
  }

  @override
  Future<void> writeWithTags(
    String key,
    Stored<T> entry,
    List<String> tags,
  ) {
    return _withOperation(() async {
      final previousTags = _currentTags(key);
      final data = _codec.encode(entry, tags: tags);
      await _box.put(key, data);
      _indexRemove(key, previousTags);
      _indexAdd(key, tags);
    });
  }

  @override
  Future<Stored<T>?> read(String key) {
    return _withOperation(() async {
      final data = _box.get(key);
      if (data == null) return null;

      try {
        return _codec.decode(data);
      } catch (e) {
        // If deserialization fails, the data is corrupted or schema changed.
        // Delete the corrupted entry and return null (cache miss).
        final previousTags = extractTags(data);
        await _box.delete(key);
        _indexRemove(key, previousTags);
        return null;
      }
    });
  }

  @override
  Future<List<String>> getTags(String key) {
    return _withOperation(() async {
      final data = _box.get(key);
      if (data == null) return [];
      return extractTags(data);
    });
  }

  @override
  Future<void> delete(String key) {
    return _withOperation(() async {
      final previousTags = _currentTags(key);
      await _box.delete(key);
      _indexRemove(key, previousTags);
    });
  }

  @override
  Future<void> clear() {
    return _withOperation(() async {
      await _box.clear();
      _tagIndex?.clear();
    });
  }

  @override
  Future<List<String>> keys() {
    return _withOperation(
      () async => _box.keys.cast<String>().toList(),
    );
  }

  @override
  Future<void> deleteByTag(String tag) {
    return _withOperation(() async {
      final keysToDelete = _keysForTag(tag);
      await _deleteKeysFromBoxAndIndex(keysToDelete);
    });
  }

  @override
  Future<void> deleteByTags(List<String> tags, {bool matchAll = false}) {
    return _withOperation(() async {
      if (tags.isEmpty) return;

      final tagSet = tags.toSet();
      final index = _ensureTagIndex();
      Set<String>? keysToDelete;

      if (matchAll) {
        // Intersection: keys present for every tag.
        for (final tag in tagSet) {
          final keysForTag = index[tag];
          if (keysForTag == null) {
            keysToDelete = {};
            break;
          }
          keysToDelete = keysToDelete == null
              ? keysForTag.toSet()
              : keysToDelete.intersection(keysForTag).toSet();
        }
        keysToDelete ??= {};
      } else {
        // Union: keys present for any tag.
        keysToDelete = {};
        for (final tag in tagSet) {
          keysToDelete.addAll(index[tag] ?? const <String>{});
        }
      }

      await _deleteKeysFromBoxAndIndex(keysToDelete.toList());
    });
  }

  @override
  Future<List<String>> getKeysByTag(String tag) {
    return _withOperation(() async => _keysForTag(tag));
  }

  /// Returns the keys associated with [tag] from the in-memory index.
  List<String> _keysForTag(String tag) {
    return _ensureTagIndex()[tag]?.toList() ?? const <String>[];
  }

  /// Deletes [keys] from the box and removes them from every tag set of
  /// the in-memory index. Tags must be read before the box deletion.
  Future<void> _deleteKeysFromBoxAndIndex(List<String> keys) async {
    if (keys.isEmpty) return;
    final keysByOldTags = <String, List<String>>{
      for (final key in keys) key: _currentTags(key),
    };
    await _deleteKeys(keys);
    for (final entry in keysByOldTags.entries) {
      _indexRemove(entry.key, entry.value);
    }
  }

  @override
  Future<void> deleteByPattern(String pattern) {
    return _withOperation(() async {
      final regex = globToRegExp(pattern);
      // Copy keys to list to avoid concurrent modification issues
      final keysToDelete = _box.keys
          .toList()
          .where((key) => regex.hasMatch(key as String))
          .cast<String>()
          .toList();
      await _deleteKeys(keysToDelete);
    });
  }

  @override
  Future<List<String>> getKeysByPattern(String pattern) {
    return _withOperation(() async {
      final regex = globToRegExp(pattern);
      // Copy keys to list to avoid concurrent modification issues
      return _box.keys
          .toList()
          .where((key) => regex.hasMatch(key as String))
          .cast<String>()
          .toList();
    });
  }

  // ============================================================
  // Private Helpers
  // ============================================================

  /// Returns the in-memory tag index, rebuilding it from a single box scan
  /// on first use after open.
  ///
  /// The scan reads only each entry's raw `tags` field — values are never
  /// deserialized. Entries that cannot be read are skipped (consistent
  /// with [read]'s corruption handling).
  Map<String, Set<String>> _ensureTagIndex() {
    final existing = _tagIndex;
    if (existing != null) return existing;

    final index = <String, Set<String>>{};
    for (final key in _box.keys) {
      try {
        final data = _box.get(key);
        if (data == null) continue;
        final tags = extractTags(data);
        for (final tag in tags) {
          index.putIfAbsent(tag, () => <String>{}).add(key as String);
        }
      } catch (_) {
        // Corrupted entry: skip it rather than failing the whole rebuild.
      }
    }
    _tagIndex = index;
    return index;
  }

  /// Removes [key] from the index's tag sets. No-op when the index hasn't
  /// been built yet — a later rebuild reflects the box state anyway.
  void _indexRemove(String key, Iterable<String> tags) {
    final index = _tagIndex;
    if (index == null) return;
    for (final tag in tags) {
      final keys = index[tag];
      if (keys == null) continue;
      keys.remove(key);
      if (keys.isEmpty) index.remove(tag);
    }
  }

  /// Adds [key] to the index's tag sets. No-op when the index hasn't been
  /// built yet — a later rebuild reflects the box state anyway.
  void _indexAdd(String key, Iterable<String> tags) {
    final index = _tagIndex;
    if (index == null) return;
    for (final tag in tags) {
      index.putIfAbsent(tag, () => <String>{}).add(key);
    }
  }

  /// Tags of the raw stored entry for [key], without deserializing the
  /// value. Returns an empty list when the key doesn't exist.
  List<String> _currentTags(String key) {
    final data = _box.get(key);
    if (data == null) return const <String>[];
    return extractTags(data);
  }

  /// Deletes multiple keys efficiently using batch delete.
  Future<void> _deleteKeys(List<String> keys) async {
    if (keys.isEmpty) return;
    await _box.deleteAll(keys);
  }
}
