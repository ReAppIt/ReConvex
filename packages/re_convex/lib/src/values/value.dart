// Ported from convex/src/values/value.ts (Apache-2.0); modified for Dart.
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:re_convex/src/common/index.dart';
import 'package:re_convex/src/values/base64.dart';

/// A Dart value serializable to JSON: `null`, [bool], [num], [String], or a
/// [List] or string-keyed [Map] of those.
typedef JSONValue = Object?;

/// A Convex value: `null`, [int] (int64), [double] (float64), [bool],
/// [String], [Uint8List] (bytes), [CommitTsPlaceholder], or a [List] or
/// `Map<String, Object?>` of values.
typedef Value = Object?;

/// The types of [Value] that represent numbers: [int] and [double].
typedef NumericValue = num;

/// An identifier for a document in Convex (`Id` / `GenericId`).
///
/// IDs are strings at runtime; generated per-table id types implement this.
extension type const GenericId(String id) implements String {}

/// The largest Convex int64.
const int maxInt64 = 0x7FFFFFFFFFFFFFFF;

/// The placeholder for a transaction's commit timestamp, which is unknown
/// until the mutation commits.
final class CommitTsPlaceholder {
  const CommitTsPlaceholder._();

  @override
  String toString() => '[unresolved commit timestamp]';
}

/// The [CommitTsPlaceholder] singleton.
@internal
const CommitTsPlaceholder commitTsPlaceholder = CommitTsPlaceholder._();

final ByteData _scratchData = ByteData(8);
final Uint8List _scratchBytes = _scratchData.buffer.asUint8List();

final Uint8List _b64Table = _buildB64Table();

Uint8List _buildB64Table() {
  final table = Uint8List(128)..fillRange(0, 128, 0xff);
  for (var i = 0; i < 26; i++) {
    table[0x41 + i] = i; // A-Z
    table[0x61 + i] = 26 + i; // a-z
  }
  for (var i = 0; i < 10; i++) {
    table[0x30 + i] = 52 + i; // 0-9
  }
  table[0x2b] = 62; // +
  table[0x2d] = 62; // - (URL-safe)
  table[0x2f] = 63; // /
  table[0x5f] = 63; // _ (URL-safe)
  return table;
}

/// Decodes an 8-byte little-endian base64 string to 64 bits, or `null` if
/// [encoded] doesn't match the canonical 12-char layout.
@internal
int? tryDecodeBase64Int64(String encoded) {
  if (encoded.length != 12 || encoded.codeUnitAt(11) != 0x3d) return null;
  final table = _b64Table;
  final u0 = encoded.codeUnitAt(0);
  final u1 = encoded.codeUnitAt(1);
  final u2 = encoded.codeUnitAt(2);
  final u3 = encoded.codeUnitAt(3);
  final u4 = encoded.codeUnitAt(4);
  final u5 = encoded.codeUnitAt(5);
  final u6 = encoded.codeUnitAt(6);
  final u7 = encoded.codeUnitAt(7);
  final u8 = encoded.codeUnitAt(8);
  final u9 = encoded.codeUnitAt(9);
  final u10 = encoded.codeUnitAt(10);
  if ((u0 | u1 | u2 | u3 | u4 | u5 | u6 | u7 | u8 | u9 | u10) >= 128) {
    return null;
  }
  final c0 = table[u0];
  final c1 = table[u1];
  final c2 = table[u2];
  final c3 = table[u3];
  final c4 = table[u4];
  final c5 = table[u5];
  final c6 = table[u6];
  final c7 = table[u7];
  final c8 = table[u8];
  final c9 = table[u9];
  final c10 = table[u10];
  if ((c0 | c1 | c2 | c3 | c4 | c5 | c6 | c7 | c8 | c9 | c10) == 0xff ||
      (c10 & 0x3) != 0) {
    return null;
  }
  final v0 = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
  final v1 = (c4 << 18) | (c5 << 12) | (c6 << 6) | c7;
  final v2 = (c8 << 12) | (c9 << 6) | c10;
  final b0 = (v0 >> 16) & 0xff;
  final b1 = (v0 >> 8) & 0xff;
  final b2 = v0 & 0xff;
  final b3 = (v1 >> 16) & 0xff;
  final b4 = (v1 >> 8) & 0xff;
  final b5 = v1 & 0xff;
  final b6 = (v2 >> 10) & 0xff;
  final b7 = (v2 >> 2) & 0xff;
  return b0 |
      (b1 << 8) |
      (b2 << 16) |
      (b3 << 24) |
      (b4 << 32) |
      (b5 << 40) |
      (b6 << 48) |
      (b7 << 56);
}

bool _isSpecial(double n) =>
    n.isNaN || n.isInfinite || (n == 0 && n.isNegative);

/// Encodes an int64 as 8 little-endian bytes in base64.
String bigIntToBase64(int value) {
  _scratchData.setInt64(0, value, Endian.little);
  return Base64.fromByteArray(_scratchBytes);
}

/// Decodes 8 little-endian base64 bytes as an int64.
int base64ToBigInt(String encoded) {
  final fast = tryDecodeBase64Int64(encoded);
  if (fast != null) return fast;
  final integerBytes = Base64.toByteArray(encoded);
  if (integerBytes.lengthInBytes != 8) {
    throw FormatException(
      'Received ${integerBytes.lengthInBytes} bytes, expected 8 for \$integer',
    );
  }
  return ByteData.sublistView(integerBytes).getInt64(0, Endian.little);
}

const int _maxIdentifierLen = 1024;

Never _throwInvalidFieldChar(String k) {
  for (var i = 0; i < k.length; i += 1) {
    final charCode = k.codeUnitAt(i);
    if (charCode < 32 || charCode >= 127) {
      throw ArgumentError(
        "Field name $k has invalid character '${k[i]}': Field names can only "
        'contain non-control ASCII characters',
      );
    }
  }
  throw ArgumentError('Invalid field name $k');
}

void _validateObjectField(String k) {
  final len = k.length;
  if (len > _maxIdentifierLen) {
    throw ArgumentError(
      'Field name $k exceeds maximum field name length $_maxIdentifierLen.',
    );
  }
  if (len > 0 && k.codeUnitAt(0) == 0x24) {
    throw ArgumentError("Field name $k starts with a '\$', which is reserved.");
  }
  var bad = 0;
  for (var i = 0; i < len; i += 1) {
    final c = k.codeUnitAt(i);
    bad |= (c - 32) | (126 - c);
  }
  if (bad < 0) {
    _throwInvalidFieldChar(k);
  }
}

Value _decodeTaggedObject(
  String key,
  JSONValue field,
  Map<String, Object?> value,
) {
  switch (key) {
    case r'$bytes':
      if (field is! String) {
        throw FormatException('Malformed \$bytes field on $value');
      }
      return Base64.toByteArray(field);
    case r'$integer':
      if (field is! String) {
        throw FormatException('Malformed \$integer field on $value');
      }
      return base64ToBigInt(field);
    case r'$float':
      if (field is! String) {
        throw FormatException('Malformed \$float field on $value');
      }
      final double float;
      final fastBits = tryDecodeBase64Int64(field);
      if (fastBits != null) {
        _scratchData.setInt64(0, fastBits, Endian.little);
        float = _scratchData.getFloat64(0, Endian.little);
      } else {
        final floatBytes = Base64.toByteArray(field);
        if (floatBytes.lengthInBytes != 8) {
          throw FormatException(
            'Received ${floatBytes.lengthInBytes} bytes, expected 8 for \$float',
          );
        }
        float = ByteData.sublistView(floatBytes).getFloat64(0, Endian.little);
      }
      if (!_isSpecial(float)) {
        throw FormatException('Float $float should be encoded as a number');
      }
      return float;
    case r'$commitTs':
      if (field != null) {
        throw FormatException('Malformed \$commitTs field on $value');
      }
      return commitTsPlaceholder;
    case r'$set':
      throw const FormatException(
        'Received a Set which is no longer supported as a Convex type.',
      );
    case r'$map':
      throw const FormatException(
        'Received a Map which is no longer supported as a Convex type.',
      );
    default:
      // Falls through to regular field validation, which rejects leading '$'.
      _validateObjectField(key);
      return value;
  }
}

/// Parses a Convex value from its JSON representation.
///
/// Every JSON number becomes a [double]; Int64s arrive as `$integer` and
/// become [int]s, bytes become [Uint8List]s.
Value jsonToConvex(JSONValue value) {
  if (value == null || value is bool || value is String) {
    return value;
  }
  if (value is num) {
    return value.toDouble();
  }
  if (value is List<Object?>) {
    return List<Object?>.generate(
      value.length,
      (i) => jsonToConvex(value[i]),
      growable: true,
    );
  }
  if (value is! Map<String, Object?>) {
    throw FormatException('Unexpected type of $value');
  }
  if (value.length == 1) {
    final key = value.keys.first;
    if (key.isNotEmpty && key.codeUnitAt(0) == 0x24) {
      return _decodeTaggedObject(key, value[key], value);
    }
  }
  final out = <String, Value>{};
  value.forEach((key, field) {
    _validateObjectField(key);
    out[key] = jsonToConvex(field);
  });
  return out;
}

/// Like [jsonToConvex], mutating freshly `jsonDecode`d lists and maps in place.
@internal
Value jsonToConvexOwned(JSONValue value) {
  if (value == null || value is bool || value is String || value is double) {
    return value;
  }
  if (value is int) {
    return value.toDouble();
  }
  if (value is List<Object?>) {
    for (var i = 0; i < value.length; i++) {
      final item = value[i];
      if (item == null || item is String || item is bool || item is double) {
        continue;
      }
      final converted = jsonToConvexOwned(item);
      if (!identical(converted, item)) {
        value[i] = converted;
      }
    }
    return value;
  }
  if (value is! Map<String, Object?>) {
    throw FormatException('Unexpected type of $value');
  }
  if (value.length == 1) {
    final key = value.keys.first;
    if (key.isNotEmpty && key.codeUnitAt(0) == 0x24) {
      return _decodeTaggedObject(key, value[key], value);
    }
  }
  value.forEach((key, field) {
    _validateObjectField(key);
    if (field == null || field is String || field is bool || field is double) {
      return;
    }
    final converted = jsonToConvexOwned(field);
    if (!identical(converted, field)) {
      value[key] = converted;
    }
  });
  return value;
}

const int _maxValueForErrorLen = 16384;

Object? _toErrorJson(Object? value) => switch (value) {
  null || bool() || String() => value,
  // JSON.stringify can't print bigints; upstream prints them as `123n`.
  int() => '${value}n',
  double() => value.isFinite ? value : null,
  Function() => '[Function]',
  Symbol() => value.toString(),
  Uint8List() || ByteBuffer() => <String, Object?>{},
  List<Object?>() => [for (final element in value) _toErrorJson(element)],
  Map<Object?, Object?>() => {
    for (final MapEntry(:key, :value) in value.entries)
      '$key': _toErrorJson(value),
  },
  _ => value.toString(),
};

/// Formats [value] as JSON for an error message, truncated to 16 KiB.
String stringifyValueForError(Object? value) {
  final str = jsonEncode(_toErrorJson(value));
  if (str.length > _maxValueForErrorLen) {
    const rest = '[...truncated]';
    var truncateAt = _maxValueForErrorLen - rest.length;
    final codeUnit = str.codeUnitAt(truncateAt - 1);
    if (codeUnit >= 0xd800 && codeUnit <= 0xdbff) {
      // don't split a surrogate pair in half
      truncateAt -= 1;
    }
    return str.substring(0, truncateAt) + rest;
  }
  return str;
}

final class _UnsupportedTypeException implements Exception {
  _UnsupportedTypeException(this.typeName, this.value);

  final String typeName;
  final Object? value;
  final List<Object> reversedPath = [];

  String formatPath() {
    if (reversedPath.isEmpty) return '';
    final buffer = StringBuffer();
    for (var i = reversedPath.length - 1; i >= 0; i--) {
      final segment = reversedPath[i];
      if (segment is int) {
        buffer.write('[$segment]');
      } else {
        buffer.write('.$segment');
      }
    }
    return buffer.toString();
  }
}

JSONValue _convexToJsonInternal(Value value) {
  if (value == null || value is String || value is bool) {
    return value;
  }
  if (value is double) {
    if (_isSpecial(value)) {
      _scratchData.setFloat64(0, value, Endian.little);
      return {r'$float': Base64.fromByteArray(_scratchBytes)};
    }
    return value;
  }
  if (value is Map<String, Object?>) {
    return _convexMapToJson(value);
  }
  if (value is List<Object?>) {
    if (value is TypedData) {
      if (value is Uint8List) {
        return {r'$bytes': Base64.fromByteArray(value)};
      }
      throw _UnsupportedTypeException('${Error.safeToString(value)} ', value);
    }
    return List<JSONValue>.generate(value.length, (i) {
      try {
        return _convexToJsonInternal(value[i]);
      } on _UnsupportedTypeException catch (e) {
        e.reversedPath.add(i);
        rethrow;
      }
    }, growable: true);
  }
  if (value is int) {
    return {r'$integer': bigIntToBase64(value)};
  }
  if (value is ByteBuffer) {
    return {r'$bytes': Base64.fromByteArray(value.asUint8List())};
  }
  if (value is CommitTsPlaceholder) {
    return {r'$commitTs': null};
  }
  if (value is TypedData) {
    throw _UnsupportedTypeException('${Error.safeToString(value)} ', value);
  }
  if (value is Set<Object?>) {
    throw _UnsupportedTypeException('Set', value.toList());
  }
  if (value is Function) {
    throw _UnsupportedTypeException('Function ', value);
  }
  if (value is Symbol) {
    throw _UnsupportedTypeException('Symbol ', value);
  }
  if (!isSimpleObject(value)) {
    throw _UnsupportedTypeException(
      value is Map ? 'Map' : '${Error.safeToString(value)} ',
      value,
    );
  }
  return _convexMapToJson(
    (value as Map<Object?, Object?>).cast<String, Value>(),
  );
}

Map<String, JSONValue> _convexMapToJson(Map<String, Object?> map) {
  final len = map.length;
  if (len == 0) return <String, JSONValue>{};
  if (len == 1) {
    final k = map.keys.first;
    _validateObjectField(k);
    try {
      return {k: _convexToJsonInternal(map[k])};
    } on _UnsupportedTypeException catch (e) {
      e.reversedPath.add(k);
      rethrow;
    }
  }
  String? prev;
  var sorted = true;
  for (final k in map.keys) {
    if (prev != null && prev.compareTo(k) > 0) {
      sorted = false;
      break;
    }
    prev = k;
  }
  final out = <String, JSONValue>{};
  if (sorted) {
    map.forEach((k, v) {
      _validateObjectField(k);
      try {
        out[k] = _convexToJsonInternal(v);
      } on _UnsupportedTypeException catch (e) {
        e.reversedPath.add(k);
        rethrow;
      }
    });
  } else {
    final keys = map.keys.toList()..sort();
    for (final k in keys) {
      _validateObjectField(k);
      try {
        out[k] = _convexToJsonInternal(map[k]);
      } on _UnsupportedTypeException catch (e) {
        e.reversedPath.add(k);
        rethrow;
      }
    }
  }
  return out;
}

String _errorMessageForUnsupportedType(
  String context,
  String typeName,
  Object? value,
  Object? originalValue,
) {
  if (context.isNotEmpty) {
    return '$typeName${stringifyValueForError(value)} is not a supported '
        'Convex type (present at path $context in original object '
        '${stringifyValueForError(originalValue)}). To learn about Convex\'s '
        'supported types, see https://docs.convex.dev/using/types.';
  }
  return '$typeName${stringifyValueForError(value)} is not a supported '
      'Convex type.';
}

/// Converts a Convex value to its JSON representation; [jsonToConvex]
/// recreates it.
///
/// Dart [int]s become int64s; use [double]s for Convex `number`s.
JSONValue convexToJson(Value value) {
  try {
    return _convexToJsonInternal(value);
  } on _UnsupportedTypeException catch (e) {
    throw ArgumentError(
      _errorMessageForUnsupportedType(
        e.formatPath(),
        e.typeName,
        e.value,
        value,
      ),
    );
  }
}

/// Writes [value] as a JSON-quoted string to [out].
@internal
void writeJsonString(StringBuffer out, String value) {
  final len = value.length;
  for (var i = 0; i < len; i++) {
    final c = value.codeUnitAt(i);
    if (c < 0x20 || c == 0x22 || c == 0x5c) {
      out.write(jsonEncode(value));
      return;
    }
  }
  out
    ..write('"')
    ..write(value)
    ..write('"');
}

void _writeValidatedKey(StringBuffer out, String k) {
  final len = k.length;
  if (len > _maxIdentifierLen) {
    throw ArgumentError(
      'Field name $k exceeds maximum field name length $_maxIdentifierLen.',
    );
  }
  if (len > 0 && k.codeUnitAt(0) == 0x24) {
    throw ArgumentError("Field name $k starts with a '\$', which is reserved.");
  }
  var needsEscape = false;
  for (var i = 0; i < len; i += 1) {
    final c = k.codeUnitAt(i);
    if (c < 32 || c >= 127) {
      throw ArgumentError(
        "Field name $k has invalid character '${k[i]}': Field names can only "
        'contain non-control ASCII characters',
      );
    }
    if (c == 0x22 || c == 0x5c) {
      needsEscape = true;
    }
  }
  if (needsEscape) {
    out.write(jsonEncode(k));
  } else {
    out
      ..write('"')
      ..write(k)
      ..write('"');
  }
}

void _writeConvexJsonInternal(StringBuffer out, Value value) {
  if (value == null) {
    out.write('null');
    return;
  }
  if (value is String) {
    writeJsonString(out, value);
    return;
  }
  if (value is double) {
    if (_isSpecial(value)) {
      _scratchData.setFloat64(0, value, Endian.little);
      out
        ..write(r'{"$float":"')
        ..write(Base64.fromByteArray(_scratchBytes))
        ..write('"}');
      return;
    }
    out.write(value);
    return;
  }
  if (value is bool) {
    out.write(value ? 'true' : 'false');
    return;
  }
  if (value is Map<String, Object?>) {
    _writeConvexMap(out, value);
    return;
  }
  if (value is List<Object?>) {
    if (value is TypedData) {
      if (value is Uint8List) {
        out
          ..write(r'{"$bytes":"')
          ..write(Base64.fromByteArray(value))
          ..write('"}');
        return;
      }
      throw _UnsupportedTypeException('${Error.safeToString(value)} ', value);
    }
    out.write('[');
    for (var i = 0; i < value.length; i++) {
      if (i > 0) out.write(',');
      try {
        _writeConvexJsonInternal(out, value[i]);
      } on _UnsupportedTypeException catch (e) {
        e.reversedPath.add(i);
        rethrow;
      }
    }
    out.write(']');
    return;
  }
  if (value is int) {
    out
      ..write(r'{"$integer":"')
      ..write(bigIntToBase64(value))
      ..write('"}');
    return;
  }
  if (value is ByteBuffer) {
    out
      ..write(r'{"$bytes":"')
      ..write(Base64.fromByteArray(value.asUint8List()))
      ..write('"}');
    return;
  }
  if (value is CommitTsPlaceholder) {
    out.write(r'{"$commitTs":null}');
    return;
  }
  if (value is TypedData) {
    throw _UnsupportedTypeException('${Error.safeToString(value)} ', value);
  }
  if (value is Set<Object?>) {
    throw _UnsupportedTypeException('Set', value.toList());
  }
  if (value is Function) {
    throw _UnsupportedTypeException('Function ', value);
  }
  if (value is Symbol) {
    throw _UnsupportedTypeException('Symbol ', value);
  }
  if (!isSimpleObject(value)) {
    throw _UnsupportedTypeException(
      value is Map ? 'Map' : '${Error.safeToString(value)} ',
      value,
    );
  }
  _writeConvexMap(out, (value as Map<Object?, Object?>).cast<String, Value>());
}

void _writeConvexMap(StringBuffer out, Map<String, Object?> map) {
  final len = map.length;
  if (len == 0) {
    out.write('{}');
    return;
  }
  if (len == 1) {
    final k = map.keys.first;
    out.write('{');
    _writeValidatedKey(out, k);
    out.write(':');
    try {
      _writeConvexJsonInternal(out, map[k]);
    } on _UnsupportedTypeException catch (e) {
      e.reversedPath.add(k);
      rethrow;
    }
    out.write('}');
    return;
  }
  // Fast check: if keys are already sorted, stream without allocating a list.
  String? prev;
  var sorted = true;
  for (final k in map.keys) {
    if (prev != null && prev.compareTo(k) > 0) {
      sorted = false;
      break;
    }
    prev = k;
  }
  out.write('{');
  if (sorted) {
    var first = true;
    map.forEach((k, v) {
      if (!first) out.write(',');
      first = false;
      _writeValidatedKey(out, k);
      out.write(':');
      try {
        _writeConvexJsonInternal(out, v);
      } on _UnsupportedTypeException catch (e) {
        e.reversedPath.add(k);
        rethrow;
      }
    });
  } else {
    final keys = map.keys.toList()..sort();
    for (var i = 0; i < keys.length; i++) {
      if (i > 0) out.write(',');
      final k = keys[i];
      _writeValidatedKey(out, k);
      out.write(':');
      try {
        _writeConvexJsonInternal(out, map[k]);
      } on _UnsupportedTypeException catch (e) {
        e.reversedPath.add(k);
        rethrow;
      }
    }
  }
  out.write('}');
}

/// Writes the canonical JSON encoding of [value] directly to [out].
@internal
void writeConvexJson(StringBuffer out, Value value) {
  try {
    _writeConvexJsonInternal(out, value);
  } on _UnsupportedTypeException catch (e) {
    throw ArgumentError(
      _errorMessageForUnsupportedType(
        e.formatPath(),
        e.typeName,
        e.value,
        value,
      ),
    );
  }
}

/// Encodes [value] directly to its canonical Convex JSON string, matching
/// `jsonEncode(convexToJson(value))` without intermediate containers.
@internal
String convexToJsonString(Value value) {
  if (value is Map<String, Object?> && value.isEmpty) {
    return '{}';
  }
  final out = StringBuffer();
  writeConvexJson(out, value);
  return out.toString();
}

bool _nanBitsEqual(double a, double b) {
  _scratchData.setFloat64(0, a, Endian.little);
  final aBits = _scratchData.getInt64(0, Endian.little);
  _scratchData.setFloat64(0, b, Endian.little);
  return aBits == _scratchData.getInt64(0, Endian.little);
}

bool _convexValueFreshEqual(Value a, Value b) {
  if (a == null) return b == null;
  if (a is String) return b is String && a == b;
  if (a is double) {
    if (b is! double) return false;
    if (a == b) return a != 0 || a.isNegative == b.isNegative;
    return a.isNaN && b.isNaN && _nanBitsEqual(a, b);
  }
  if (a is bool) return b is bool && a == b;
  if (a is int) return b is int && a == b;
  if (a is Map<String, Object?>) {
    return b is Map<String, Object?> && convexArgsFreshEqual(a, b);
  }
  if (a is List<Object?> && a is! TypedData) {
    if (b is! List<Object?> || b is TypedData) return false;
    final len = a.length;
    if (len != b.length) return false;
    if (len == 0) return true;
    // Reused mutable lists fall back to canonical JSON so edits aren't missed.
    if (identical(a, b)) return false;
    for (var i = 0; i < len; i++) {
      if (!_convexValueFreshEqual(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is CommitTsPlaceholder) return b is CommitTsPlaceholder;
  return false;
}

/// Zero-allocation structural equality for freshly constructed Convex arg maps.
///
/// Returns `false` if any non-empty container is reused by identity so callers
/// fall back to [convexToJsonString] and still detect in-place mutations.
@internal
bool convexArgsFreshEqual(Map<String, Value> a, Map<String, Value> b) {
  final len = a.length;
  if (len != b.length) return false;
  if (len == 0) return true;
  if (identical(a, b)) return false;
  for (final k in a.keys) {
    final bv = b[k];
    if (bv == null && !b.containsKey(k)) return false;
    if (!_convexValueFreshEqual(a[k], bv)) return false;
  }
  return true;
}
