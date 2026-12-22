/// A small JSON Schema check for tool arguments: `type`, `properties`,
/// `required`, `enum`, `minimum` / `maximum` and array `items`. Enough for the
/// tool definitions smabo uses; anything else in a schema is ignored.
library;

/// Why [value] does not fit [schema], or null when it does.
String? schemaError(Object? value, Map<String, dynamic> schema, [String path = 'args']) {
  final type = schema['type'];
  if (type is String && !_isType(value, type)) return '$path must be $type';
  if (type is List && !type.any((t) => t is String && _isType(value, t))) {
    return '$path must be one of ${type.join(', ')}';
  }
  final options = schema['enum'];
  if (options is List && !options.contains(value)) {
    return '$path must be one of ${options.join(', ')}';
  }
  if (value is num) {
    final min = schema['minimum'];
    final max = schema['maximum'];
    if (min is num && value < min) return '$path must be at least $min';
    if (max is num && value > max) return '$path must be at most $max';
  }
  if (value is Map) {
    final required = schema['required'];
    if (required is List) {
      for (final k in required) {
        if (!value.containsKey(k)) return '$path.$k is required';
      }
    }
    final props = schema['properties'];
    if (props is Map) {
      for (final e in props.entries) {
        if (!value.containsKey(e.key) || e.value is! Map) continue;
        final err = schemaError(value[e.key], (e.value as Map).cast<String, dynamic>(), '$path.${e.key}');
        if (err != null) return err;
      }
    }
  }
  if (value is List) {
    final items = schema['items'];
    if (items is Map) {
      for (var i = 0; i < value.length; i++) {
        final err = schemaError(value[i], items.cast<String, dynamic>(), '$path[$i]');
        if (err != null) return err;
      }
    }
  }
  return null;
}

bool _isType(Object? v, String type) => switch (type) {
      'object' => v is Map,
      'array' => v is List,
      'string' => v is String,
      'integer' => v is int || (v is double && v == v.truncateToDouble()),
      'number' => v is num,
      'boolean' => v is bool,
      'null' => v == null,
      _ => true,
    };
