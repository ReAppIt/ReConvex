// Replaces convex/src/values/compare_utf8.ts (vendored compare-utf8) with a rune comparison.

/// Compares two strings as if they were UTF-8 encoded byte arrays.
///
/// UTF-8 byte order equals code point order, so this compares runes.
int compareUTF8(String a, String b) {
  final aLen = a.length;
  final bLen = b.length;
  final minLen = aLen < bLen ? aLen : bLen;
  for (var i = 0; i < minLen; i++) {
    final ca = a.codeUnitAt(i);
    final cb = b.codeUnitAt(i);
    if (ca != cb) {
      if (ca < 0xd800 && cb < 0xd800) {
        return ca - cb;
      }
      // If the prior identical unit was a high surrogate, one string may form a
      // surrogate pair while the other has a lone high surrogate.
      if (i > 0) {
        final prev = a.codeUnitAt(i - 1);
        if (prev >= 0xd800 && prev <= 0xdbff) {
          final aLow = ca >= 0xdc00 && ca <= 0xdfff;
          final bLow = cb >= 0xdc00 && cb <= 0xdfff;
          if (aLow != bLow) return aLow ? 1 : -1;
          if (aLow) return ca - cb;
        }
      }
      return _runeAt(a, i, ca) - _runeAt(b, i, cb);
    }
  }
  return aLen - bLen;
}

int _runeAt(String s, int index, int unit) {
  if (unit >= 0xd800 && unit <= 0xdbff && index + 1 < s.length) {
    final next = s.codeUnitAt(index + 1);
    if (next >= 0xdc00 && next <= 0xdfff) {
      return 0x10000 + ((unit - 0xd800) << 10) + (next - 0xdc00);
    }
  }
  return unit;
}

/// Whether [a] sorts after [b] in UTF-8 order.
bool greaterThan(String a, String b) => compareUTF8(a, b) > 0;

/// Whether [a] sorts after or equal to [b] in UTF-8 order.
bool greaterThanEq(String a, String b) => compareUTF8(a, b) >= 0;

/// Whether [a] sorts before [b] in UTF-8 order.
bool lessThan(String a, String b) => compareUTF8(a, b) < 0;

/// Whether [a] sorts before or equal to [b] in UTF-8 order.
bool lessThanEq(String a, String b) => compareUTF8(a, b) <= 0;
