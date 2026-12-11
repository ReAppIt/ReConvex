import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:re_convex/re_convex.dart';
import 'package:re_convex/src/browser/sync/protocol.dart'
    show JsonMap, longToU64;
import 'package:re_convex/src/vendor/long.dart';

import '../support/fakes.dart';
import '../support/jwt.dart';
import '../support/loopback_convex_server.dart';

JsonMap _queryUpdated(
  int queryId,
  Object? value, {
  String? journal,
  List<String> logLines = const [],
}) => {
  'type': 'QueryUpdated',
  'queryId': queryId,
  'value': value,
  'logLines': logLines,
  'journal': journal,
};

JsonMap _queryFailed(int queryId, String errorMessage, {Object? errorData}) => {
  'type': 'QueryFailed',
  'queryId': queryId,
  'errorMessage': errorMessage,
  'logLines': <String>[],
  'errorData': ?errorData,
};

JsonMap _page(
  List<Object?> items, {
  required String continueCursor,
  bool isDone = false,
  String? splitCursor,
  String? pageStatus,
}) => {
  'page': items,
  'isDone': isDone,
  'continueCursor': continueCursor,
  'splitCursor': splitCursor,
  'pageStatus': pageStatus,
};

Future<void> _waitFor(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  group('real TCP WebSocket sync integration', () {
    test('end-to-end queries, rich Convex values, optimistic mutation commit '
        'gating, actions, and ConvexError propagation', () async {
      final server = await LoopbackConvexServer.start();
      final client = ConvexReactClient(
        server.address,
        ConvexReactClientOptions(logger: instantiateNoopLogger()),
      );
      try {
        final itemsQuery =
            makeFunctionReference<
              QueryType,
              Map<String, Value>,
              Map<String, Value>
            >('items:summary');
        final addMutation =
            makeFunctionReference<MutationType, Map<String, Value>, int>(
              'items:add',
            );
        final runAction =
            makeFunctionReference<ActionType, Map<String, Value>, String>(
              'items:syncExternal',
            );

        final observed = <Map<String, Value>>[];
        final watch = client.watchQuery(itemsQuery, {'room': 'main'});
        final unsubscribe = watch.onUpdate(() {
          try {
            final local = watch.localQueryResult();
            if (local != null) observed.add(local.value);
          } on Object catch (_) {}
        });

        // Default WebSocket connects to /api/1.51.2/sync with no client header.
        final connect = await server.receive();
        expect(connect['type'], 'Connect');
        expect(server.connectedUris.single.path, '/api/$version/sync');
        expect(server.wsRequestHeaders.single['convex-client'], isNull);

        // Initial empty ModifyQuerySet then Add for items:summary.
        final firstMod = await server.receive();
        expect(firstMod['type'], 'ModifyQuerySet');
        JsonMap? addMod;
        for (final mod
            in (firstMod['modifications']! as List).cast<JsonMap>()) {
          if (mod['type'] == 'Add') addMod = mod;
        }
        if (addMod == null) {
          final secondMod = await server.receive();
          expect(secondMod['type'], 'ModifyQuerySet');
          addMod = (secondMod['modifications']! as List).single as JsonMap;
        }
        expect(addMod['udfPath'], 'items:summary');
        final queryId = addMod['queryId']! as int;
        final querySetVersion =
            firstMod['modifications']!.toString().contains('Add')
            ? firstMod['newVersion']! as int
            : 2;

        // Push rich Convex values: int64, special float, bytes, nested list.
        final payloadBytes = Uint8List.fromList([0, 42, 255]);
        server.send(
          transition(
            startVersion: stateVersion(ts: 0),
            endVersion: stateVersion(querySet: querySetVersion, ts: 10),
            modifications: [
              _queryUpdated(
                queryId,
                convexToJson({
                  'count': 9007199254740993, // > 2^53 int64
                  'ratio': double.infinity,
                  'negZero': -0.0,
                  'blob': payloadBytes,
                  'tags': <Object?>['initial'],
                }),
              ),
            ],
          ).json,
        );

        await _waitFor(() => observed.length == 1);
        expect(observed.last['count'], 9007199254740993);
        expect(observed.last['ratio'], double.infinity);
        expect((observed.last['negZero']! as double).isNegative, isTrue);
        expect(observed.last['blob'], payloadBytes);
        expect(observed.last['tags'], ['initial']);

        // Mutation with optimistic update: updates UI immediately and gates
        // completion until the transition passes the mutation commit ts.
        var mutationCompleted = false;
        final mutationFuture = client
            .mutation(
              addMutation,
              {'tag': 'optimistic'},
              optimisticUpdate: (store, args) {
                final current = store.getQuery(itemsQuery, {'room': 'main'});
                if (current != null) {
                  store.setQuery(
                    itemsQuery,
                    {'room': 'main'},
                    (
                      value: {
                        ...current.value,
                        'tags': <Object?>['initial', args['tag']],
                      },
                    ),
                  );
                }
              },
            )
            .then((v) {
              mutationCompleted = true;
              return v;
            });

        // Optimistic update applied synchronously before server responds.
        expect(observed.last['tags'], ['initial', 'optimistic']);

        final mutMsg = await server.receiveWhere(
          (m) => m['type'] == 'Mutation',
        );
        final reqId = mutMsg['requestId']! as int;
        expect(mutMsg['udfPath'], 'items:add');

        // Server commits mutation at ts=50, but transition is only at ts=20.
        server
          ..send(mutationSuccess(reqId, result: convexToJson(2), ts: 50))
          ..send(
            transition(
              startVersion: stateVersion(querySet: querySetVersion, ts: 10),
              endVersion: stateVersion(querySet: querySetVersion, ts: 20),
            ).json,
          );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(mutationCompleted, isFalse);
        expect(observed.last['tags'], ['initial', 'optimistic']);

        // Transition reaches ts=50: server truth replaces optimistic state
        // and the mutation future resolves.
        server.send(
          transition(
            startVersion: stateVersion(querySet: querySetVersion, ts: 20),
            endVersion: stateVersion(querySet: querySetVersion, ts: 50),
            modifications: [
              _queryUpdated(
                queryId,
                convexToJson({
                  'count': 2,
                  'tags': <Object?>['initial', 'committed'],
                }),
              ),
            ],
          ).json,
        );

        expect(await mutationFuture, 2);
        await _waitFor(
          () => (observed.last['tags']! as List).contains('committed'),
        );
        expect(observed.last['count'], 2);

        // Action success + ConvexError round-trip.
        final actionOk = client.action(runAction, {'id': 'a1'});
        final actionMsg1 = await server.receiveWhere(
          (m) => m['type'] == 'Action',
        );
        server.send({
          'type': 'ActionResponse',
          'requestId': actionMsg1['requestId'],
          'success': true,
          'result': 'synced',
          'logLines': <String>[],
        });
        expect(await actionOk, 'synced');

        final actionErr = client.action(runAction, {'id': 'bad'});
        final actionMsg2 = await server.receiveWhere(
          (m) => m['type'] == 'Action',
        );
        server.send({
          'type': 'ActionResponse',
          'requestId': actionMsg2['requestId'],
          'success': false,
          'result': 'Forbidden',
          'errorData': convexToJson({'code': 403, 'retryable': false}),
          'logLines': <String>[],
        });
        await expectLater(
          actionErr,
          throwsA(
            isA<ConvexError<Value>>().having((e) => e.data, 'data', {
              'code': 403.0,
              'retryable': false,
            }),
          ),
        );

        // Query failure delivers ConvexError from watch.localQueryResult().
        Object? queryError;
        final errorWatch = client.watchQuery(itemsQuery, {'room': 'main'});
        final unsubErr = errorWatch.onUpdate(() {
          try {
            errorWatch.localQueryResult();
          } on Object catch (e) {
            queryError = e;
          }
        });
        server.send(
          transition(
            startVersion: stateVersion(querySet: querySetVersion, ts: 50),
            endVersion: stateVersion(querySet: querySetVersion, ts: 60),
            modifications: [
              _queryFailed(
                queryId,
                'Access denied',
                errorData: {'reason': 'revoked'},
              ),
            ],
          ).json,
        );
        await _waitFor(() => queryError != null);
        expect(
          queryError,
          isA<ConvexError<Value>>().having((e) => e.data, 'data', {
            'reason': 'revoked',
          }),
        );

        // Double unsubscribe is safe and sends one Remove.
        unsubErr();
        unsubErr();
        unsubscribe();
        unsubscribe();
        final removeMsg = await server.receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) => (mod as JsonMap)['type'] == 'Remove',
              ),
        );
        expect((removeMsg['modifications']! as List).single, {
          'type': 'Remove',
          'queryId': queryId,
        });
      } finally {
        await client.close();
        await server.close();
      }
    });

    test('reassembles multi-part TransitionChunk over real TCP', () async {
      final server = await LoopbackConvexServer.start();
      final client = ConvexReactClient(
        server.address,
        ConvexReactClientOptions(logger: instantiateNoopLogger()),
      );
      try {
        final bigQuery =
            makeFunctionReference<
              QueryType,
              Map<String, Value>,
              Map<String, Value>
            >('docs:large');
        final completer = Completer<Map<String, Value>>();
        final watch = client.watchQuery(bigQuery, noArgs);
        final unsub = watch.onUpdate(() {
          final res = watch.localQueryResult();
          if (res != null && !completer.isCompleted) {
            completer.complete(res.value);
          }
        });

        await server.receiveWhere((m) => m['type'] == 'Connect');
        final add = await server.receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).isNotEmpty,
        );
        final queryId =
            ((add['modifications']! as List).single as JsonMap)['queryId']!
                as int;
        final qsVersion = add['newVersion']! as int;

        final largeText = 'hello 🌍 ' * 400;
        final bytes = Uint8List.fromList(List.generate(256, (i) => i));
        server.sendChunkedTransition(
          transition(
            startVersion: stateVersion(ts: 0),
            endVersion: stateVersion(querySet: qsVersion, ts: 5),
            modifications: [
              _queryUpdated(
                queryId,
                convexToJson({
                  'text': largeText,
                  'bytes': bytes,
                  'seq': 123456789012345,
                }),
              ),
            ],
          ).json,
          parts: 5,
        );

        final decoded = await completer.future.timeout(
          const Duration(seconds: 5),
        );
        expect(decoded['text'], largeText);
        expect(decoded['bytes'], bytes);
        expect(decoded['seq'], 123456789012345);
        unsub();
      } finally {
        await client.close();
        await server.close();
      }
    });

    test('disconnect, online recovery, maxObservedTimestamp, journal replay, '
        'mutation resend, and in-flight action failure', () async {
      final server = await LoopbackConvexServer.start();
      void Function()? triggerOnline;
      final client = ConvexReactClient(
        server.address,
        ConvexReactClientOptions(
          logger: instantiateNoopLogger(),
          subscribeToOnline: (onOnline) {
            triggerOnline = onOnline;
            return () => triggerOnline = null;
          },
        ),
      );
      try {
        final states = <ConvexConnectionState>[];
        final unsubState = client.subscribeToConnectionState(states.add);

        final query = anyQuery('feed:list');
        final watch = client.watchQuery(query, {'limit': 10.0});
        final values = <Value>[];
        final unsubQuery = watch.onUpdate(() {
          final res = watch.localQueryResult();
          if (res != null) values.add(res.value);
        });

        await server.receiveWhere((m) => m['type'] == 'Connect');
        final add = await server.receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).isNotEmpty,
        );
        final queryId =
            ((add['modifications']! as List).single as JsonMap)['queryId']!
                as int;
        final qsVersion = add['newVersion']! as int;

        // Server delivers initial result + journal at ts=77.
        server.send(
          transition(
            startVersion: stateVersion(ts: 0),
            endVersion: stateVersion(querySet: qsVersion, ts: 77),
            modifications: [
              _queryUpdated(queryId, 'v1', journal: 'journal-cursor-1'),
            ],
          ).json,
        );
        await _waitFor(() => values.length == 1);
        expect(watch.journal(), 'journal-cursor-1');

        // Start a mutation and an action while connected.
        final mutFuture = client.mutation(anyMutation('feed:post'), {
          'text': 'hi',
        });
        final actFuture = client.action(anyAction('feed:notify'), noArgs);
        final origMut = await server.receiveWhere(
          (m) => m['type'] == 'Mutation',
        );
        await server.receiveWhere((m) => m['type'] == 'Action');

        // Force server disconnect with a long-backoff overload error.
        await server.closeSocket(1011, 'TextIndexTooLarge');
        await _waitFor(() => !client.connectionState().isWebSocketConnected);
        expect(client.connectionState().hasEverConnected, isTrue);

        // Trigger online recovery to skip the 3s backoff immediately.
        triggerOnline!();
        await server.waitForConnection(1);

        // In-flight action fails on reconnect; mutation and query replay.
        await expectLater(
          actFuture,
          throwsA(
            isA<Exception>().having(
              (e) => e.toString(),
              'message',
              contains('Connection lost while action was in flight'),
            ),
          ),
        );

        final reconnect = await server.receiveWhere(
          (m) => m['type'] == 'Connect',
        );
        expect(reconnect['connectionCount'], 1);
        expect(reconnect['lastCloseReason'], 'TextIndexTooLarge');
        expect(
          reconnect['maxObservedTimestamp'],
          longToU64(Long.fromNumber(77)),
        );

        final replayedQs = await server.receiveWhere(
          (m) => m['type'] == 'ModifyQuerySet',
        );
        final replayedAdd =
            (replayedQs['modifications']! as List).single as JsonMap;
        expect(replayedAdd['queryId'], queryId);
        expect(replayedAdd['journal'], 'journal-cursor-1');

        final replayedMut = await server.receiveWhere(
          (m) => m['type'] == 'Mutation',
        );
        expect(replayedMut['requestId'], origMut['requestId']);

        final recoveryEvent = await server.receiveWhere(
          (m) =>
              m['type'] == 'Event' &&
              m['eventType'] == 'NetworkRecoveryReconnect',
        );
        expect(recoveryEvent['event'], isA<Map<String, Object?>>());

        // Complete replayed mutation and transition past ts=100.
        server
          ..send(
            mutationSuccess(
              replayedMut['requestId']! as int,
              result: 'posted',
              ts: 100,
            ),
          )
          ..send(
            transition(
              startVersion: stateVersion(ts: 0),
              endVersion: stateVersion(querySet: 1, ts: 100),
              modifications: [_queryUpdated(queryId, 'v2')],
            ).json,
          );

        expect(await mutFuture, 'posted');
        await _waitFor(() => values.contains('v2'));
        await _waitFor(() => client.connectionState().connectionRetries == 0);
        expect(states.any((s) => !s.isWebSocketConnected), isTrue);
        expect(states.last.isWebSocketConnected, isTrue);

        unsubQuery();
        unsubState();
      } finally {
        await client.close();
        await server.close();
      }
    });

    test('auth lifecycle over real TCP: initial token, AuthError refresh, '
        'reconnect with fresh token, and clearAuth', () async {
      final server = await LoopbackConvexServer.start();
      final client = ConvexReactClient(
        server.address,
        ConvexReactClientOptions(logger: instantiateNoopLogger()),
      );
      try {
        final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final token1 = jwtEncode({'iat': nowSec, 'exp': nowSec + 3600});
        final token2 = jwtEncode({
          'iat': nowSec + 1,
          'exp': nowSec + 7200,
          'sub': 'u1',
        });
        var refreshCalls = 0;
        final authChanges = <bool>[];
        final refreshStates = <bool>[];

        client.setAuth(
          ({required forceRefreshToken}) async {
            if (forceRefreshToken) {
              refreshCalls++;
              return token2;
            }
            return token1;
          },
          authChanges.add,
          refreshStates.add,
        );

        await server.receiveWhere((m) => m['type'] == 'Connect');
        final auth1 = await server.receiveWhere(
          (m) => m['type'] == 'Authenticate',
        );
        expect(auth1['tokenType'], 'User');
        expect(auth1['value'], token1);

        // Confirm cached token (triggers preemptive refresh to token2).
        server.send(
          transition(
            startVersion: stateVersion(ts: 0, identity: 0),
            endVersion: stateVersion(ts: 1, identity: 1),
          ).json,
        );
        await _waitFor(() => authChanges.isNotEmpty);
        expect(authChanges, [true]);

        final auth2 = await server.receiveWhere(
          (m) => m['type'] == 'Authenticate',
        );
        expect(auth2['value'], token2);
        server.send(
          transition(
            startVersion: stateVersion(ts: 1, identity: 1),
            endVersion: stateVersion(ts: 2, identity: 2),
          ).json,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));

        // Simulate server rejecting expired token -> stops socket, fetches
        // a fresh token, reconnects, and confirms.
        final token3 = jwtEncode({
          'iat': nowSec + 2,
          'exp': nowSec + 10800,
          'sub': 'u1',
        });
        client.setAuth(
          ({required forceRefreshToken}) async {
            if (forceRefreshToken) {
              refreshCalls++;
              return token3;
            }
            return token2;
          },
          authChanges.add,
          refreshStates.add,
        );
        final authReconfig = await server.receiveWhere(
          (m) => m['type'] == 'Authenticate' && m['value'] == token2,
        );
        final baseVer = authReconfig['baseVersion']! as int;

        server.send({
          'type': 'AuthError',
          'error': 'OIDC token expired',
          'baseVersion': baseVer,
          'authUpdateAttempted': true,
        });

        await server.waitForConnection(1);
        final authAfterError = await server.receiveWhere(
          (m) => m['type'] == 'Authenticate',
        );
        expect(authAfterError['value'], token3);
        expect(refreshCalls, greaterThanOrEqualTo(2));
        expect(refreshStates, contains(true));

        server.send(
          transition(
            startVersion: stateVersion(ts: 0, identity: 0),
            endVersion: stateVersion(ts: 1, identity: 1),
          ).json,
        );
        await _waitFor(() => refreshStates.last == false);

        // clearAuth sends Authenticate(None).
        client.clearAuth();
        final clearMsg = await server.receiveWhere(
          (m) => m['type'] == 'Authenticate' && m['tokenType'] == 'None',
        );
        expect(clearMsg['tokenType'], 'None');
      } finally {
        await client.close();
        await server.close();
      }
    });

    test(
      'ConvexClient deduplicated updates and paginated loadMore + split over '
      'real TCP',
      () async {
        final server = await LoopbackConvexServer.start();
        final client = ConvexClient(
          server.address,
          ConvexClientOptions(logger: instantiateNoopLogger()),
        );
        try {
          final listQuery =
              makeFunctionReference<
                QueryType,
                Map<String, Value>,
                PaginationResult<String>
              >('messages:list');

          final snapshots = <PaginatedQueryResult<String>>[];
          final unsub = client.onPaginatedUpdate_experimental(
            listQuery,
            {'channel': 'general'},
            initialNumItems: 2,
            callback: snapshots.add,
          );

          await server.receiveWhere((m) => m['type'] == 'Connect');
          final add1 = await server.receiveWhere(
            (m) =>
                m['type'] == 'ModifyQuerySet' &&
                (m['modifications']! as List).isNotEmpty,
          );
          final q1 =
              ((add1['modifications']! as List).single as JsonMap)['queryId']!
                  as int;
          var qsVersion = add1['newVersion']! as int;

          // Deliver page 1.
          server.send(
            transition(
              startVersion: stateVersion(ts: 0),
              endVersion: stateVersion(querySet: qsVersion, ts: 10),
              modifications: [
                _queryUpdated(q1, _page(['m1', 'm2'], continueCursor: 'c1')),
              ],
            ).json,
          );
          await _waitFor(
            () =>
                snapshots.isNotEmpty &&
                snapshots.last.status == PaginationStatus.canLoadMore,
          );
          expect(snapshots.last.results, ['m1', 'm2']);
          expect(unsub.getCurrentValue()?.value.results, ['m1', 'm2']);

          // Load page 2.
          expect(snapshots.last.loadMore(2), isTrue);
          final add2 = await server.receiveWhere(
            (m) =>
                m['type'] == 'ModifyQuerySet' &&
                (m['modifications']! as List).isNotEmpty,
          );
          final q2 =
              ((add2['modifications']! as List).single as JsonMap)['queryId']!
                  as int;
          final prevQs = qsVersion;
          qsVersion = add2['newVersion']! as int;

          server.send(
            transition(
              startVersion: stateVersion(querySet: prevQs, ts: 10),
              endVersion: stateVersion(querySet: qsVersion, ts: 20),
              modifications: [
                _queryUpdated(
                  q2,
                  _page(['m3'], continueCursor: 'c2', isDone: true),
                ),
              ],
            ).json,
          );
          await _waitFor(
            () => snapshots.last.status == PaginationStatus.exhausted,
          );
          expect(snapshots.last.results, ['m1', 'm2', 'm3']);

          // Trigger a page split on page 1.
          server.send(
            transition(
              startVersion: stateVersion(querySet: qsVersion, ts: 20),
              endVersion: stateVersion(querySet: qsVersion, ts: 30),
              modifications: [
                _queryUpdated(
                  q1,
                  _page(
                    ['m1', 'm1b', 'm2', 'm2b'],
                    continueCursor: 'c1',
                    splitCursor: 'mid',
                    pageStatus: 'SplitRecommended',
                  ),
                ),
              ],
            ).json,
          );
          final splitAdd1 = await server.receiveWhere(
            (m) =>
                m['type'] == 'ModifyQuerySet' &&
                (m['modifications']! as List).any(
                  (mod) => (mod as JsonMap)['type'] == 'Add',
                ),
          );
          final splitQ1 =
              ((splitAdd1['modifications']! as List).single
                      as JsonMap)['queryId']!
                  as int;
          final splitAdd2 = await server.receiveWhere(
            (m) =>
                m['type'] == 'ModifyQuerySet' &&
                (m['modifications']! as List).any(
                  (mod) => (mod as JsonMap)['type'] == 'Add',
                ),
          );
          final splitQ2 =
              ((splitAdd2['modifications']! as List).single
                      as JsonMap)['queryId']!
                  as int;
          final prevSplitQs = qsVersion;
          qsVersion = splitAdd2['newVersion']! as int;

          // Deliver both halves of the split -> original page 1 is removed.
          server.send(
            transition(
              startVersion: stateVersion(querySet: prevSplitQs, ts: 30),
              endVersion: stateVersion(querySet: qsVersion, ts: 40),
              modifications: [
                _queryUpdated(
                  splitQ1,
                  _page(['m1', 'm1b'], continueCursor: 'mid'),
                ),
                _queryUpdated(
                  splitQ2,
                  _page(['m2', 'm2b'], continueCursor: 'c1'),
                ),
              ],
            ).json,
          );

          final removeOld = await server.receiveWhere(
            (m) =>
                m['type'] == 'ModifyQuerySet' &&
                (m['modifications']! as List).any(
                  (mod) =>
                      (mod as JsonMap)['type'] == 'Remove' &&
                      mod['queryId'] == q1,
                ),
          );
          expect(removeOld['type'], 'ModifyQuerySet');
          expect(unsub.getCurrentValue()?.value.results, [
            'm1',
            'm1b',
            'm2',
            'm2b',
            'm3',
          ]);

          unsub();
        } finally {
          await client.close();
          await server.close();
        }
      },
    );
  });

  group('real HTTP integration (ConvexHttpClient + Dio)', () {
    test('query, consistentQuery recovery, queued vs unqueued mutations, '
        'actions, auth headers, and ConvexError 560 over loopback HTTP', () async {
      var tsCalls = 0;
      final gateFirstMutation = Completer<void>();
      final mutationOrder = <String>[];

      final server = await LoopbackConvexServer.start(
        httpHandler: (req) async {
          switch (req.path) {
            case '/api/query_ts':
              tsCalls++;
              if (tsCalls == 1) {
                return (status: 500, body: 'temporary outage');
              }
              return (
                status: 200,
                body: {'ts': longToU64(Long.fromNumber(42))},
              );
            case '/api/query_at_ts':
              final body = jsonDecode(req.body) as JsonMap;
              return (
                status: 200,
                body: {
                  'status': 'success',
                  'value': convexToJson({'ts': body['ts'], 'n': 7}),
                },
              );
            case '/api/query':
              return (
                status: 200,
                body: {
                  'status': 'success',
                  'value': convexToJson(Uint8List.fromList([9, 8, 7])),
                },
              );
            case '/api/mutation':
              final body = jsonDecode(req.body) as JsonMap;
              final tag =
                  ((body['args']! as List).single as JsonMap)['tag']! as String;
              mutationOrder.add('start:$tag');
              if (tag == 'first') {
                await gateFirstMutation.future;
              }
              mutationOrder.add('end:$tag');
              return (
                status: 200,
                body: {'status': 'success', 'value': 'done:$tag'},
              );
            case '/api/action':
              return (
                status: 560,
                body: {
                  'status': 'error',
                  'errorMessage': 'Quota exceeded',
                  'errorData': convexToJson({'limit': 100}),
                },
              );
            default:
              return (status: 404, body: {'error': 'unknown'});
          }
        },
      );

      final httpClient = ConvexHttpClient(
        server.address,
        logger: instantiateNoopLogger(),
      )..setAuth('secret-jwt');

      try {
        // Real HTTP query with bytes decoding + headers.
        final bytesQuery =
            makeFunctionReference<QueryType, Map<String, Value>, Uint8List>(
              'files:get',
            );
        expect(await httpClient.query(bytesQuery, noArgs), [9, 8, 7]);
        expect(
          server.httpRequests.last.headers['convex-client'],
          'npm-$version',
        );
        expect(
          server.httpRequests.last.headers['authorization'],
          'Bearer secret-jwt',
        );

        // consistentQuery recovers after first /api/query_ts 500 and reuses ts.
        final snapshotQuery =
            makeFunctionReference<
              QueryType,
              Map<String, Value>,
              Map<String, Value>
            >('snap:get');
        await expectLater(
          httpClient.consistentQuery(snapshotQuery, noArgs),
          throwsException,
        );
        final snap1 = await httpClient.consistentQuery(snapshotQuery, noArgs);
        final snap2 = await httpClient.consistentQuery(snapshotQuery, noArgs);
        expect(snap1['ts'], longToU64(Long.fromNumber(42)));
        expect(snap2['ts'], snap1['ts']);
        expect(snap1['n'], 7);
        expect(tsCalls, 2);

        // Queued mutations run strictly sequentially; skipQueue runs in parallel.
        final mutRef =
            makeFunctionReference<MutationType, Map<String, Value>, String>(
              'work:step',
            );
        final m1 = httpClient.mutation(mutRef, {'tag': 'first'});
        final m2 = httpClient.mutation(mutRef, {'tag': 'second'});
        final mSkip = httpClient.mutation(mutRef, {
          'tag': 'urgent',
        }, skipQueue: true);

        expect(await mSkip, 'done:urgent');
        await _waitFor(() => mutationOrder.contains('start:first'));
        expect(mutationOrder, isNot(contains('start:second')));

        gateFirstMutation.complete();
        expect(await m1, 'done:first');
        expect(await m2, 'done:second');
        expect(
          mutationOrder.indexOf('end:first'),
          lessThan(mutationOrder.indexOf('start:second')),
        );

        // HTTP 560 ConvexError.
        await expectLater(
          httpClient.action(anyAction('quota:check'), noArgs),
          throwsA(
            isA<ConvexError<Value>>()
                .having((e) => e.message, 'message', 'Quota exceeded')
                .having((e) => e.data, 'data', {'limit': 100}),
          ),
        );
      } finally {
        httpClient.close();
        await server.close();
      }
    });
  });
}
