// Ported from convex/src/browser/sync/udf_path_utils.ts (Apache-2.0); modified for Dart.
import 'dart:convert';

import 'package:re_convex/src/values/value.dart';

/// Adds `:default` to a bare module path and strips a `.js` extension.
String canonicalizeUdfPath(String udfPath) {
  final colonIndex = udfPath.lastIndexOf(':');
  if (colonIndex == -1) {
    final moduleName = udfPath.endsWith('.js')
        ? udfPath.substring(0, udfPath.length - 3)
        : udfPath;
    return '$moduleName:default';
  }
  if (colonIndex >= 3 && udfPath.startsWith('.js', colonIndex - 3)) {
    return '${udfPath.substring(0, colonIndex - 3)}'
        '${udfPath.substring(colonIndex)}';
  }
  return udfPath;
}

/// A string representing the name and arguments of a query.
///
/// Its serialization isn't stable; tokens never leave the client.
extension type const QueryToken(String value) implements String {}

/// A [QueryToken] of a paginated query.
extension type const PaginatedQueryToken(String value) implements QueryToken {}

/// The [QueryToken] of [udfPath] called with [args].
QueryToken serializePathAndArgs(String udfPath, Map<String, Value> args) {
  final canonical = canonicalizeUdfPath(udfPath);
  final out = StringBuffer('{"udfPath":');
  writeJsonString(out, canonical);
  if (args.isEmpty) {
    out.write(',"args":{}}');
    return QueryToken(out.toString());
  }
  out.write(',"args":');
  writeConvexJson(out, args);
  out.write('}');
  return QueryToken(out.toString());
}

/// The token of a paginated query; [args] exclude `paginationOpts`.
PaginatedQueryToken serializePaginatedPathAndArgs(
  String udfPath,
  Map<String, Value> args, {
  required int initialNumItems,
  required int id,
}) {
  final out = StringBuffer('{"type":"paginated","udfPath":');
  writeJsonString(out, canonicalizeUdfPath(udfPath));
  out.write(',"args":');
  writeConvexJson(out, args);
  out
    ..write(',"options":{"id":')
    ..write(id.toDouble())
    ..write(',"initialNumItems":')
    ..write(initialNumItems.toDouble())
    ..write('}}');
  return PaginatedQueryToken(out.toString());
}

/// Whether [token] came from [serializePaginatedPathAndArgs].
bool serializedQueryTokenIsPaginated(QueryToken token) {
  if (token.startsWith('{"type":"paginated",')) return true;
  if (token.startsWith('{"udfPath":')) return false;
  return (jsonDecode(token) as Map<String, Object?>)['type'] == 'paginated';
}
