// Ported from convex/src/values/compare.ts (Apache-2.0); modified for Dart.
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:re_convex/src/common/index.dart';
import 'package:re_convex/src/values/compare_utf8.dart';
import 'package:re_convex/src/values/value.dart';

final class _Undefined {
  const _Undefined();
}

/// Stands for JS `undefined` in [compareValues]: it sorts before every value.
@internal
const Object undefinedValue = _Undefined();

/// Compares two Convex values in the order Convex indexes sort them.
int compareValues(Value k1, Value k2) {
  if (identical(k1, k2)) return 0;
  final r1 = _typeRank(k1);
  final r2 = _typeRank(k2);
  if (r1 != r2) {
    return r1 < r2 ? -1 : 1;
  }
  switch (r1) {
    case 0:
    case 1:
      return 0;
    case 2:
      final i1 = k1 is CommitTsPlaceholder ? maxInt64 : k1! as int;
      final i2 = k2 is CommitTsPlaceholder ? maxInt64 : k2! as int;
      return i1 < i2 ? -1 : (i1 == i2 ? 0 : 1);
    case 3:
      return _compareNumbers(k1! as double, k2! as double);
    case 4:
      final b1 = k1! as bool;
      final b2 = k2! as bool;
      return b1 == b2 ? 0 : (b1 ? 1 : -1);
    case 5:
      final cmp = compareUTF8(k1! as String, k2! as String);
      return cmp < 0 ? -1 : (cmp > 0 ? 1 : 0);
    case 6:
      final a = k1! as Uint8List;
      final b = k2! as Uint8List;
      final minLen = a.length < b.length ? a.length : b.length;
      for (var i = 0; i < minLen; i++) {
        final diff = a[i] - b[i];
        if (diff != 0) return diff < 0 ? -1 : 1;
      }
      return a.length < b.length ? -1 : (a.length > b.length ? 1 : 0);
    case 7:
      final a = k1! as List<Object?>;
      final b = k2! as List<Object?>;
      final minLen = a.length < b.length ? a.length : b.length;
      for (var i = 0; i < minLen; i++) {
        final cmp = compareValues(a[i], b[i]);
        if (cmp != 0) return cmp;
      }
      return a.length < b.length ? -1 : (a.length > b.length ? 1 : 0);
    default:
      final o1 = k1 is Map<String, Object?> ? k1 : parseArgs(k1);
      final o2 = k2 is Map<String, Object?> ? k2 : parseArgs(k2);
      if (o1.isEmpty && o2.isEmpty) return 0;
      if (o1.length == 1 && o2.length == 1) {
        final key1 = o1.keys.first;
        final key2 = o2.keys.first;
        final keyCmp = compareUTF8(key1, key2);
        if (keyCmp != 0) return keyCmp < 0 ? -1 : 1;
        return compareValues(o1[key1], o2[key2]);
      }
      final keys1 = o1.keys.toList();
      if (keys1.length > 1) keys1.sort();
      final keys2 = o2.keys.toList();
      if (keys2.length > 1) keys2.sort();
      final minLen = keys1.length < keys2.length ? keys1.length : keys2.length;
      for (var i = 0; i < minLen; i++) {
        final keyCmp = compareUTF8(keys1[i], keys2[i]);
        if (keyCmp != 0) return keyCmp < 0 ? -1 : 1;
        final valCmp = compareValues(o1[keys1[i]], o2[keys2[i]]);
        if (valCmp != 0) return valCmp;
      }
      return keys1.length < keys2.length
          ? -1
          : (keys1.length > keys2.length ? 1 : 0);
  }
}

int _typeRank(Value v) {
  if (v is _Undefined) return 0;
  if (v == null) return 1;
  if (v is int || v is CommitTsPlaceholder) return 2;
  if (v is double) return 3;
  if (v is bool) return 4;
  if (v is String) return 5;
  if (v is Uint8List) return 6;
  if (v is List<Object?>) return 7;
  return 9;
}

final ByteData _scratchBits = ByteData(8);

int _bits(double v) => (_scratchBits..setFloat64(0, v)).getInt64(0);

int _compareNumbers(double v1, double v2) {
  // Handle NaN values
  if (v1.isNaN || v2.isNaN) {
    final v1Bits = _bits(v1);
    final v2Bits = _bits(v2);
    // The sign bit is the most significant bit (bit 63)
    final v1Sign = v1Bits < 0;
    final v2Sign = v2Bits < 0;

    // If one value is NaN and the other isn't, use sign bits first
    if (v1.isNaN != v2.isNaN) {
      if (v1.isNaN) {
        return v1Sign ? -1 : 1;
      }
      return v2Sign ? 1 : -1;
    }

    // If both are NaN, compare their binary representations
    if (v1Sign != v2Sign) {
      return v1Sign ? -1 : 1; // true means negative
    }
    return v1Bits < v2Bits ? -1 : (v1Bits == v2Bits ? 0 : 1);
  }

  final v1NegativeZero = v1 == 0 && v1.isNegative;
  final v2NegativeZero = v2 == 0 && v2.isNegative;
  if (v1 == v2 && v1NegativeZero == v2NegativeZero) {
    return 0;
  }
  if (v1NegativeZero) {
    return v2 == 0 ? -1 : -v2.sign.toInt();
  }
  if (v2NegativeZero) {
    return v1 == 0 ? 1 : v1.sign.toInt();
  }

  // Handle regular number comparison
  return v1 < v2 ? -1 : 1;
}
