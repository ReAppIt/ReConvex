// Ported from convex/src/browser/simple_client.ts (Apache-2.0); modified for Dart.
import 'dart:async';

import 'package:meta/meta.dart';
import 'package:re_convex/src/browser/sync/client.dart';
import 'package:re_convex/src/browser/sync/optimistic_updates.dart';
import 'package:re_convex/src/browser/sync/paginated_query_client.dart';
import 'package:re_convex/src/browser/sync/pagination.dart';
import 'package:re_convex/src/browser/sync/udf_path_utils.dart';
import 'package:re_convex/src/common/index.dart';
import 'package:re_convex/src/server/api.dart';
import 'package:re_convex/src/server/authentication.dart';
import 'package:re_convex/src/server/pagination.dart';
import 'package:re_convex/src/values/value.dart';

/// Options for [ConvexClient].
class ConvexClientOptions extends BaseConvexClientOptions {
  /// Creates the options.
  const ConvexClientOptions({
    this.disabled = false,
    super.webSocketConstructor,
    super.verbose,
    super.logger,
    super.reportDebugInfoToConvex,
    super.onServerDisconnectError,
    super.skipConvexDeploymentUrlCheck,
    super.authRefreshTokenLeeway,
    super.expectAuth,
    super.initialAuthTokenReuse,
    super.subscribeToOnline,
  });

  /// Creates a client that never connects, for code that runs without a
  /// backend.
  final bool disabled;
}

/// Stops a subscription; call it, or call [unsubscribe].
final class Unsubscribe<T> {
  Unsubscribe._(this._unsubscribe, this._getCurrentValue, this._getQueryLogs);

  final void Function() _unsubscribe;
  final ({T value})? Function() _getCurrentValue;
  final List<String>? Function() _getQueryLogs;

  /// Stops the subscription.
  void call() => _unsubscribe();

  /// Stops the subscription.
  void unsubscribe() => _unsubscribe();

  /// The current result, or `null` while it is loading.
  ({T value})? getCurrentValue() => _getCurrentValue();

  /// The log lines of the current result.
  @internal
  List<String>? getQueryLogs() => _getQueryLogs();
}

// The bookkeeping of one registered callback.
final class _QueryInfo {
  _QueryInfo({
    required this.queryToken,
    required this.order,
    required this.isPaginated,
    required this.decode,
    required this.callback,
    required this.onError,
    required this.unsubscribe,
  });

  final QueryToken queryToken;
  final int order;
  final bool isPaginated;
  // Turns the raw local result into the callback's type.
  final Object? Function(Object? result) decode;
  final void Function(Object? result) callback;
  final void Function(Object error)? onError;
  final void Function() unsubscribe;
  bool hasEverRun = false;
  bool unsubscribed = false;
}

/// Subscribes to Convex query functions and runs mutations and actions over
/// a WebSocket, without a UI framework.
///
/// Subscriptions with the same query and arguments share one server query.
class ConvexClient {
  /// Connects to the deployment at [address], like
  /// `https://small-mouse-123.convex.cloud`.
  ConvexClient(
    String address, [
    ConvexClientOptions options = const ConvexClientOptions(),
  ]) : _disabled = options.disabled {
    if (!options.skipConvexDeploymentUrlCheck) {
      validateDeploymentUrl(address);
    }
    if (!_disabled) {
      final client = BaseConvexClient(
        address,
        (_) {}, // NOP, let the paginated query client do it all
        options,
      );
      _client = client;
      _paginatedClient = PaginatedQueryClient(client, _transition);
    }
  }

  final Map<QueryToken, List<_QueryInfo>> _listenersByToken = {};
  final List<_QueryInfo> _unrunListeners = [];
  int _nextListenerOrder = 0;
  int _listenerCount = 0;
  BaseConvexClient? _client;
  PaginatedQueryClient? _paginatedClient;
  // A synthetic server event to run callbacks the first time.
  Timer? _callNewListenersWithCurrentValuesTimer;
  bool _closed = false;
  final bool _disabled;

  /// Whether [close] was called.
  bool get closed => _closed;

  /// The underlying [BaseConvexClient]; throws when [disabled].
  BaseConvexClient get client {
    final client = _client;
    if (client != null) return client;
    throw StateError('ConvexClient is disabled');
  }

  /// The paginated query client; throws when [disabled].
  @internal
  PaginatedQueryClient get paginatedClient {
    final paginatedClient = _paginatedClient;
    if (paginatedClient != null) return paginatedClient;
    throw StateError('ConvexClient is disabled');
  }

  /// Whether this client never connects.
  bool get disabled => _disabled;

  /// Calls [callback] with each new result of [query]; it also runs soon
  /// after registering when a result is already in memory.
  ///
  /// Query errors go to [onError], or to the zone when it is null.
  Unsubscribe<R> onUpdate<A, R>(
    FunctionReference<QueryType, A, R> query,
    A args,
    void Function(R result) callback, [
    void Function(Object error)? onError,
  ]) {
    if (disabled) {
      return _createDisabledUnsubscribe<R>();
    }

    // BaseConvexClient takes care of deduplicating queries subscriptions...
    final (:queryToken, :unsubscribe) = client.subscribe(
      getFunctionName(query),
      parseArgs(args),
    );

    // ...but we still need to bookkeep callbacks to actually call them.
    final queryInfo = _QueryInfo(
      queryToken: queryToken,
      order: _nextListenerOrder++,
      isPaginated: false,
      decode: query.decodeResult,
      callback: (result) => callback(result as R),
      onError: onError,
      unsubscribe: unsubscribe,
    );
    _addListener(queryInfo);

    // A result in memory runs the callback soon, not on a server update.
    if (_queryResultReady(queryToken)) {
      _unrunListeners.add(queryInfo);
      _callNewListenersWithCurrentValuesTimer ??= Timer(
        Duration.zero,
        _callNewListenersWithCurrentValues,
      );
    }

    var unsubscribed = false;
    return Unsubscribe<R>._(
      () {
        if (unsubscribed || closed) {
          // all unsubscribes already ran
          return;
        }
        unsubscribed = true;
        _removeListener(queryInfo);
        unsubscribe();
      },
      () => switch (client.localQueryResultByToken(queryToken)) {
        null => null,
        (:final value) => (value: query.decodeResult(value)),
      },
      () => client.localQueryLogsByToken(queryToken),
    );
  }

  /// Calls [callback] with each new result of the paginated [query].
  ///
  /// An experimental preview: caching, page splitting and the options may
  /// change. [args] exclude `paginationOpts`.
  Unsubscribe<PaginatedQueryResult<Item>>
  // ignore: non_constant_identifier_names, upstream name.
  onPaginatedUpdate_experimental<A, Item>(
    FunctionReference<QueryType, A, PaginationResult<Item>> query,
    A args, {
    required int initialNumItems,
    required void Function(PaginatedQueryResult<Item> result) callback,
    void Function(Object error)? onError,
  }) {
    if (disabled) {
      return _createDisabledUnsubscribe<PaginatedQueryResult<Item>>();
    }

    // Simple client doesn't use IDs; these queries needn't stay separate.
    const id = -1;
    final (:paginatedQueryToken, :unsubscribe) = paginatedClient.subscribe(
      getFunctionName(query),
      parseArgs(args),
      initialNumItems: initialNumItems,
      id: id,
    );

    final queryInfo = _QueryInfo(
      queryToken: paginatedQueryToken,
      order: _nextListenerOrder++,
      isPaginated: true,
      decode: (result) => _typed<Item>(result! as PaginatedQueryResult<Value>),
      callback: (result) => callback(result! as PaginatedQueryResult<Item>),
      onError: onError,
      unsubscribe: unsubscribe,
    );
    _addListener(queryInfo);

    // A result already in memory runs the callback soon.
    if (paginatedClient.localQueryResultByToken(paginatedQueryToken) != null) {
      _unrunListeners.add(queryInfo);
      _callNewListenersWithCurrentValuesTimer ??= Timer(
        Duration.zero,
        _callNewListenersWithCurrentValues,
      );
    }

    var unsubscribed = false;
    return Unsubscribe<PaginatedQueryResult<Item>>._(
      () {
        if (unsubscribed || closed) {
          // all unsubscribes already ran
          return;
        }
        unsubscribed = true;
        _removeListener(queryInfo);
        unsubscribe();
      },
      () {
        final result = paginatedClient.localQueryResultByToken(
          paginatedQueryToken,
        );
        return result == null ? null : (value: _typed<Item>(result));
      },
      // Paginated queries don't aggregate their logs
      () => const [],
    );
  }

  void _addListener(_QueryInfo queryInfo) {
    (_listenersByToken[queryInfo.queryToken] ??= []).add(queryInfo);
    _listenerCount++;
  }

  void _removeListener(_QueryInfo queryInfo) {
    queryInfo.unsubscribed = true;
    final list = _listenersByToken[queryInfo.queryToken];
    if (list != null && list.remove(queryInfo)) {
      _listenerCount--;
      if (list.isEmpty) {
        _listenersByToken.remove(queryInfo.queryToken);
      }
    }
  }

  static PaginatedQueryResult<Item> _typed<Item>(
    PaginatedQueryResult<Value> result,
  ) {
    final results = result.results;
    if (results is List<Item>) {
      return PaginatedQueryResult<Item>(
        results: results,
        status: result.status,
        loadMore: result.loadMore,
      );
    }
    return PaginatedQueryResult<Item>(
      results: List<Item>.generate(
        results.length,
        (i) => results[i] as Item,
        growable: true,
      ),
      status: result.status,
      loadMore: result.loadMore,
    );
  }

  // Run callbacks that never ran, if their query has a result now.
  void _callNewListenersWithCurrentValues() {
    _callNewListenersWithCurrentValuesTimer = null;
    if (_unrunListeners.isEmpty) return;
    final pending = _unrunListeners.toList();
    _unrunListeners.clear();
    for (final queryInfo in pending) {
      if (queryInfo.unsubscribed || queryInfo.hasEverRun) continue;
      final ready = queryInfo.isPaginated
          ? _paginatedClient?.localQueryResultByToken(
                  PaginatedQueryToken(queryInfo.queryToken),
                ) !=
                null
          : client.hasLocalQueryResultByToken(queryInfo.queryToken);
      if (ready) {
        _invokeListener(queryInfo);
      } else {
        _unrunListeners.add(queryInfo);
      }
    }
  }

  bool _queryResultReady(QueryToken queryToken) =>
      client.hasLocalQueryResultByToken(queryToken);

  Unsubscribe<T> _createDisabledUnsubscribe<T>() =>
      Unsubscribe<T>._(() {}, () => null, () => null);

  /// Closes the connection and drops every callback.
  Future<void> close() async {
    if (disabled) return;
    _callNewListenersWithCurrentValuesTimer?.cancel();
    _callNewListenersWithCurrentValuesTimer = null;
    // prevent pending updates
    _listenersByToken.clear();
    _unrunListeners.clear();
    _listenerCount = 0;
    _closed = true;
    _paginatedClient = null;
    return client.close();
  }

  /// The current JWT auth token and decoded claims.
  ({String token, Map<String, Object?> decoded})? getAuth() {
    if (disabled) return null;
    return client.getCurrentAuthClaims();
  }

  /// Sets the source of auth tokens; [fetchToken] runs again whenever a
  /// token expires, and returns `null` when no token can be had.
  void setAuth(
    AuthTokenFetcher fetchToken, [
    void Function(bool isAuthenticated)? onChange,
  ]) {
    if (disabled) return;
    client.setAuth(fetchToken, onChange ?? (_) {});
  }

  /// Authenticates with an admin key, optionally acting as [identity].
  @internal
  void setAdminAuth(String token, [UserIdentityAttributes? identity]) {
    if (closed) {
      throw StateError('ConvexClient has already been closed.');
    }
    if (disabled) return;
    client.setAdminAuth(token, identity);
  }

  void _transition(ExtendedTransition transition) {
    if (_listenerCount == 0) return;
    final queries = transition.queries;
    final paginatedQueries = transition.paginatedQueries;
    final total = queries.length + paginatedQueries.length;
    if (total == 0) return;

    if (total == 1) {
      final token = queries.length == 1
          ? queries.first.token
          : paginatedQueries.first.token;
      final list = _listenersByToken[token];
      if (list == null || list.isEmpty) return;
      if (list.length == 1) {
        _invokeListener(list.first);
      } else {
        for (final queryInfo in list.toList()) {
          _invokeListener(queryInfo);
        }
      }
      return;
    }

    List<_QueryInfo>? toRun;
    var matchedTokens = 0;
    for (final query in queries) {
      final list = _listenersByToken[query.token];
      if (list == null || list.isEmpty) continue;
      (toRun ??= []).addAll(list);
      matchedTokens++;
    }
    for (final query in paginatedQueries) {
      final list = _listenersByToken[query.token];
      if (list == null || list.isEmpty) continue;
      (toRun ??= []).addAll(list);
      matchedTokens++;
    }
    if (toRun == null) return;
    // Call callbacks in the order they were registered.
    if (matchedTokens > 1) {
      toRun.sort((a, b) => a.order.compareTo(b.order));
    }
    for (final queryInfo in toRun) {
      _invokeListener(queryInfo);
    }
  }

  void _invokeListener(_QueryInfo queryInfo) {
    queryInfo.hasEverRun = true;
    final queryToken = queryInfo.queryToken;
    Object? newValue;
    try {
      final Object? result;
      if (queryInfo.isPaginated) {
        final paginated = _paginatedClient?.localQueryResultByToken(
          PaginatedQueryToken(queryToken),
        );
        if (paginated == null) return;
        result = paginated;
      } else {
        final local = client.localQueryResultByToken(queryToken);
        // A typed callback can't receive "loading".
        if (local == null) return;
        result = local.value;
      }
      newValue = queryInfo.decode(result);
    } on Object catch (error, stackTrace) {
      final onError = queryInfo.onError;
      if (onError != null) {
        onError(error);
      } else {
        // Make some noise without unsubscribing or failing to call other callbacks.
        Zone.current.handleUncaughtError(error, stackTrace);
      }
      return;
    }
    queryInfo.callback(newValue);
  }

  /// Runs [mutation]; [optimisticUpdate] updates local query results until
  /// it completes.
  Future<R> mutation<A, R>(
    FunctionReference<MutationType, A, R> mutation,
    A args, {
    OptimisticUpdate<A>? optimisticUpdate,
  }) async {
    if (disabled) throw StateError('ConvexClient is disabled');
    final result = await client.mutation(
      getFunctionName(mutation),
      parseArgs(args),
      optimisticUpdate: optimisticUpdate == null
          ? null
          : (store, rawArgs) => optimisticUpdate(store, rawArgs as A),
    );
    return mutation.decodeResult(result);
  }

  /// Runs [action].
  Future<R> action<A, R>(
    FunctionReference<ActionType, A, R> action,
    A args,
  ) async {
    if (disabled) throw StateError('ConvexClient is disabled');
    final result = await client.action(
      getFunctionName(action),
      parseArgs(args),
    );
    return action.decodeResult(result);
  }

  /// Fetches a query result once.
  Future<R> query<A, R>(FunctionReference<QueryType, A, R> query, A args) {
    if (disabled) throw StateError('ConvexClient is disabled');
    final value = client.localQueryResult(
      getFunctionName(query),
      parseArgs(args),
    );
    if (value != null) return Future.value(query.decodeResult(value.value));

    final completer = Completer<R>();
    late final Unsubscribe<R> unsubscribe;
    unsubscribe = onUpdate(
      query,
      args,
      (value) {
        unsubscribe();
        completer.complete(value);
      },
      (error) {
        unsubscribe();
        completer.completeError(error);
      },
    );
    return completer.future;
  }

  /// The current [ConvexConnectionState] with the Convex backend.
  ConvexConnectionState connectionState() {
    if (disabled) throw StateError('ConvexClient is disabled');
    return client.connectionState();
  }

  /// Calls [cb] each time the [ConvexConnectionState] changes; returns a
  /// function that stops it.
  void Function() subscribeToConnectionState(
    void Function(ConvexConnectionState connectionState) cb,
  ) {
    if (disabled) return () {};
    return client.subscribeToConnectionState(cb);
  }
}
