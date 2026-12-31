import 'package:syncache/syncache.dart';

/// Converts cache entries to and from the map shape stored in Hive boxes.
class EntryCodec<T> {
  final T Function(Map<String, dynamic> json) fromJson;
  final Map<String, dynamic> Function(T value) toJson;

  const EntryCodec(this.fromJson, this.toJson);

  /// Serializes a [Stored] entry with its tags for storage in Hive.
  Map<String, dynamic> encode(
    Stored<T> entry, {
    required List<String> tags,
  }) {
    return {
      'value': toJson(entry.value),
      'meta': _serializeMetadata(entry.meta),
      'tags': tags,
    };
  }

  /// Deserializes a Hive map back into a [Stored] entry.
  Stored<T> decode(Map<dynamic, dynamic> data) {
    final valueJson = _castMap(data['value'] as Map<dynamic, dynamic>);
    final metaJson = _castMap(data['meta'] as Map<dynamic, dynamic>);

    return Stored<T>(
      value: fromJson(valueJson),
      meta: _deserializeMetadata(metaJson),
    );
  }

  /// Serializes [Metadata] to a JSON-compatible map.
  Map<String, dynamic> _serializeMetadata(Metadata meta) {
    return {
      'version': meta.version,
      'storedAt': meta.storedAt.toIso8601String(),
      if (meta.ttl != null) 'ttlMs': meta.ttl!.inMilliseconds,
      if (meta.etag != null) 'etag': meta.etag,
      if (meta.lastModified != null)
        'lastModified': meta.lastModified!.toIso8601String(),
    };
  }

  /// Deserializes a JSON map back into [Metadata].
  Metadata _deserializeMetadata(Map<String, dynamic> json) {
    return Metadata(
      version: json['version'] as int,
      storedAt: DateTime.parse(json['storedAt'] as String),
      ttl: json['ttlMs'] != null
          ? Duration(milliseconds: json['ttlMs'] as int)
          : null,
      etag: json['etag'] as String?,
      lastModified: json['lastModified'] != null
          ? DateTime.parse(json['lastModified'] as String)
          : null,
    );
  }

  /// Recursively casts a Hive map to a proper Dart `Map<String, dynamic>`.
  ///
  /// Hive stores maps as `Map<dynamic, dynamic>`, but JSON serialization
  /// typically expects `Map<String, dynamic>`. This method performs the
  /// recursive conversion.
  Map<String, dynamic> _castMap(Map<dynamic, dynamic> map) {
    return map.map((key, value) {
      final castKey = key as String;
      if (value is Map<dynamic, dynamic>) {
        return MapEntry(castKey, _castMap(value));
      } else if (value is List) {
        return MapEntry(castKey, _castList(value));
      }
      return MapEntry(castKey, value);
    });
  }

  /// Recursively casts a Hive list to handle nested maps.
  List<dynamic> _castList(List<dynamic> list) {
    return list.map((item) {
      if (item is Map<dynamic, dynamic>) {
        return _castMap(item);
      } else if (item is List) {
        return _castList(item);
      }
      return item;
    }).toList();
  }
}

/// Extracts tags from a serialized entry.
///
/// Returns an empty list if:
/// - The 'tags' field is missing or null
/// - The 'tags' field contains invalid data
List<String> extractTags(Map<dynamic, dynamic> data) {
  final tags = data['tags'];
  if (tags == null) return [];
  if (tags is! List) return [];

  try {
    return tags.cast<String>().toList();
  } catch (e) {
    // If cast fails (non-string elements), return empty list
    return [];
  }
}

/// Converts a glob pattern to a RegExp.
///
/// Supported wildcards:
/// - `*` matches any sequence of characters (including empty)
/// - `?` matches exactly one character
///
/// All other regex metacharacters are escaped.
RegExp globToRegExp(String pattern) {
  final escaped = pattern
      .replaceAll(r'\', r'\\')
      .replaceAll('.', r'\.')
      .replaceAll('+', r'\+')
      .replaceAll('(', r'\(')
      .replaceAll(')', r'\)')
      .replaceAll('[', r'\[')
      .replaceAll(']', r'\]')
      .replaceAll('{', r'\{')
      .replaceAll('}', r'\}')
      .replaceAll('^', r'\^')
      .replaceAll(r'$', r'\$')
      .replaceAll('|', r'\|')
      .replaceAll('*', '.*')
      .replaceAll('?', '.');
  return RegExp('^$escaped\$', dotAll: true);
}
