// Ported from convex/src/browser/sync/remote_query_set.ts (Apache-2.0); modified for Dart.
import 'package:re_convex/src/browser/logging.dart';
import 'package:re_convex/src/browser/sync/function_result.dart';
import 'package:re_convex/src/browser/sync/protocol.dart';
import 'package:re_convex/src/values/value.dart';
import 'package:re_convex/src/vendor/long.dart';

/// The query results received on the current WebSocket connection.
///
/// It lacks queries still waiting for their first transition, queries that
/// only optimistic updates populate, and queries the server removed.
class RemoteQuerySet {
  /// Creates an empty set; `queryPath` names a query for its log lines.
  RemoteQuerySet(this._queryPath, this._logger);

  QuerySetVersion _querySet = 0;
  Long _ts = Long.fromNumber(0);
  IdentityVersion _identity = 0;
  final Map<QueryId, FunctionResult> _remoteQuerySet = {};
  final String? Function(QueryId queryId) _queryPath;
  final ConvexLogger _logger;

  /// Applies [transition]; throws when it doesn't start at the current
  /// version.
  ///
  /// When [valuesDecoded] is true, modification values are already Convex
  /// values; otherwise [ownedJson] converts freshly parsed JSON in place.
  void transition(
    Transition transition, {
    bool ownedJson = false,
    bool valuesDecoded = false,
    Long? endTs,
  }) {
    final start = transition.startVersion;
    final startTs = start.ts;
    if (_querySet != start.querySet ||
        _ts.notEquals(startTs) ||
        _identity != start.identity) {
      throw StateError(
        'Invalid start version: $startTs:${start.querySet}:'
        '${start.identity}, transitioning from $_ts:'
        '$_querySet:$_identity',
      );
    }
    for (final modification in transition.modifications) {
      switch (modification.type) {
        case 'QueryUpdated':
          final logLines = modification.logLines;
          if (logLines.isNotEmpty) {
            final queryPath = _queryPath(modification.queryId);
            if (queryPath != null) {
              for (final line in logLines) {
                logForFunction(
                  _logger,
                  LogLevel.info,
                  UdfType.query,
                  queryPath,
                  line,
                );
              }
            }
          }
          final value = valuesDecoded
              ? modification.value
              : (ownedJson
                    ? jsonToConvexOwned(modification.value)
                    : jsonToConvex(modification.value));
          _remoteQuerySet[modification.queryId] = FunctionSuccess(
            value: value,
            logLines: logLines,
          );
        case 'QueryFailed':
          final logLines = modification.logLines;
          if (logLines.isNotEmpty) {
            final queryPath = _queryPath(modification.queryId);
            if (queryPath != null) {
              for (final line in logLines) {
                logForFunction(
                  _logger,
                  LogLevel.info,
                  UdfType.query,
                  queryPath,
                  line,
                );
              }
            }
          }
          _remoteQuerySet[modification.queryId] = FunctionFailure(
            errorMessage: modification.errorMessage,
            errorData: modification.hasErrorData
                ? (
                    value: valuesDecoded
                        ? modification.errorData
                        : (ownedJson
                              ? jsonToConvexOwned(modification.errorData)
                              : jsonToConvex(modification.errorData)),
                  )
                : null,
            logLines: logLines,
          );
        case 'QueryRemoved':
          _remoteQuerySet.remove(modification.queryId);
        default:
          throw StateError('Invalid modification ${modification.type}');
      }
    }
    final end = transition.endVersion;
    _querySet = end.querySet;
    _ts = endTs ?? end.ts;
    _identity = end.identity;
  }

  /// The results by query id.
  Map<QueryId, FunctionResult> remoteQueryResults() => _remoteQuerySet;

  /// The server timestamp of the current version.
  Long timestamp() => _ts;
}
