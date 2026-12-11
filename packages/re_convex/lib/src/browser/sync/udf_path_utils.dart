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
QueryToken serializePathAndArgs(String udfPath, Map<String, Value> args) =>
    QueryToken(
      jsonEncode({
        'udfPath': canonicalizeUdfPath(udfPath),
        'args': convexToJson(args),
      }),
    );

/// The token of a paginated query; [args] exclude `paginationOpts`.
PaginatedQueryToken serializePaginatedPathAndArgs(
  String udfPath,
  Map<String, Value> args, {
  required int initialNumItems,
  required int id,
}) => PaginatedQueryToken(
  jsonEncode({
    'type': 'paginated',
    'udfPath': canonicalizeUdfPath(udfPath),
    'args': convexToJson(args),
    'options': convexToJson({
      'initialNumItems': initialNumItems.toDouble(),
      'id': id.toDouble(),
    }),
  }),
);

/// Whether [token] came from [serializePaginatedPathAndArgs].
bool serializedQueryTokenIsPaginated(QueryToken token) {
  if (token.startsWith('{"type":"paginated",')) return true;
  if (token.startsWith('{"udfPath":')) return false;
  return (jsonDecode(token) as Map<String, Object?>)['type'] == 'paginated';
}
