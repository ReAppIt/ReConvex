/// Names a generated member can't take: Dart's reserved words, the members
/// every object has, and the extension types' own members.
const Set<String> _reserved = {
  'assert',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'default',
  'do',
  'else',
  'enum',
  'extends',
  'false',
  'final',
  'finally',
  'for',
  'if',
  'in',
  'is',
  'new',
  'null',
  'rethrow',
  'return',
  'super',
  'switch',
  'this',
  'throw',
  'true',
  'try',
  'var',
  'void',
  'while',
  'with',
  'fromValue',
  'hashCode',
  'json',
  'noSuchMethod',
  'runtimeType',
  'toString',
};

final RegExp _nonAlnum = RegExp('[^A-Za-z0-9]+');
final RegExp _leadingDigit = RegExp('^[0-9]');
final RegExp _leadingUnderscores = RegExp('^_+');

List<String> _words(String s) =>
    s.split(_nonAlnum).where((w) => w.isNotEmpty).toList();

String _capitalize(String w) => w[0].toUpperCase() + w.substring(1);

String _escape(String identifier) {
  if (identifier.isEmpty) return r'$';
  if (_leadingDigit.hasMatch(identifier)) return '\$$identifier';
  return _reserved.contains(identifier) ? '${identifier}_' : identifier;
}

/// [s] as a lowerCamelCase member name, like `user_settings` →
/// `userSettings`; reserved words get a `_` suffix.
String lowerCamel(String s) {
  final words = _words(s);
  if (words.isEmpty) return r'$';
  final first = words.first;
  return _escape(
    first[0].toLowerCase() +
        first.substring(1) +
        words.skip(1).map(_capitalize).join(),
  );
}

/// [s] as an UpperCamelCase type name part, like `user_settings` →
/// `UserSettings`.
String pascal(String s) {
  final words = _words(s);
  if (words.isEmpty) return r'$';
  final name = words.map(_capitalize).join();
  return _leadingDigit.hasMatch(name) ? '\$$name' : name;
}

/// The getter name of an object field; leading underscores are dropped, so
/// `_id` is `id` and `_creationTime` is `creationTime`.
String fieldName(String key) =>
    lowerCamel(key.replaceFirst(_leadingUnderscores, ''));

/// A string literal for [value] in generated code.
String stringLiteral(String value) {
  final buffer = StringBuffer("'");
  for (var i = 0; i < value.length; i++) {
    final cu = value.codeUnitAt(i);
    switch (cu) {
      case 0x5c: // \
        buffer.write(r'\\');
      case 0x27: // '
        buffer.write(r"\'");
      case 0x24: // $
        buffer.write(r'\$');
      case 0x0a: // \n
        buffer.write(r'\n');
      case 0x0d: // \r
        buffer.write(r'\r');
      case 0x09: // \t
        buffer.write(r'\t');
      default:
        if (cu < 0x20 || cu == 0x7f) {
          buffer.write(r'\x');
          buffer.write(cu.toRadixString(16).padLeft(2, '0'));
        } else {
          buffer.writeCharCode(cu);
        }
    }
  }
  buffer.write("'");
  return buffer.toString();
}
