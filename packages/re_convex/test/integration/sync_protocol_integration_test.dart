import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:re_convex/re_convex.dart';
import 'package:re_convex/src/browser/sync/protocol.dart'
    show JsonMap, longToU64;
import 'package:re_convex/src/values/value.dart'
    show bigIntToBase64, commitTsPlaceholder;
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

    test('large (>64KB) transitions decode on worker isolate with strict FIFO '
        'ordering, chunk assembly, and clean close', () async {
      final server = await LoopbackConvexServer.start();
      final transitionVersions = <int>[];
      final client = BaseConvexClient(
        server.address,
        (_) {},
        BaseConvexClientOptions(logger: instantiateNoopLogger()),
      );
      client.addOnTransitionHandler(
        (t) => transitionVersions.add(t.timestamp.bits),
      );
      try {
        final subLarge = client.subscribe('bulk:list', noArgs);
        final subSmall = client.subscribe('meta:status', noArgs);

        await server.receiveWhere((m) => m['type'] == 'Connect');
        final initQs = await server.receiveWhere(
          (m) => m['type'] == 'ModifyQuerySet',
        );
        final initMods = (initQs['modifications']! as List).cast<JsonMap>();
        final qLarge = initMods[0]['queryId']! as int;
        final qSmall = initMods[1]['queryId']! as int;
        final qsVersion = initQs['newVersion']! as int;

        // Build a >64KB transition containing all Convex wire types.
        final largeDocs = [
          for (var i = 0; i < 350; i++)
            {
              '_id': 'doc_$i',
              'idx': i,
              'big': {r'$integer': bigIntToBase64(1000000000000 + i)},
              'bytes': {r'$bytes': 'AQID'},
              'body': 'payload-$i-${'x' * 120}',
              if (i == 0) 'nan': {r'$float': 'AAAAAAAA+H8='},
              if (i == 0) 'negZero': {r'$float': 'AAAAAAAAAIA='},
              if (i == 0) 'ts': {r'$commitTs': null},
            },
        ];
        final largeTransition = transition(
          startVersion: stateVersion(ts: 0),
          endVersion: stateVersion(querySet: qsVersion, ts: 10),
          modifications: [_queryUpdated(qLarge, largeDocs)],
        ).json;
        expect(jsonEncode(largeTransition).length, greaterThan(64 * 1024));

        // Immediately follow with a small transition depending on ts=10 -> ts=20.
        // Out-of-order delivery would throw Invalid start version.
        final smallAfterLarge = transition(
          startVersion: stateVersion(querySet: qsVersion, ts: 10),
          endVersion: stateVersion(querySet: qsVersion, ts: 20),
          modifications: [_queryUpdated(qSmall, 'after-large')],
        ).json;

        server
          ..send(largeTransition)
          ..send(smallAfterLarge);

        await _waitFor(
          () => client.localQueryResultByToken(subSmall.queryToken) != null,
        );
        expect(transitionVersions, [10, 20]);
        expect(
          client.localQueryResultByToken(subSmall.queryToken)?.value,
          'after-large',
        );
        final decodedDocs =
            client.localQueryResultByToken(subLarge.queryToken)!.value!
                as List<Object?>;
        expect(decodedDocs, hasLength(350));
        final firstDoc = decodedDocs.first! as Map<String, Object?>;
        expect(firstDoc['idx'], isA<double>());
        expect(firstDoc['big'], 1000000000000);
        expect(firstDoc['bytes'], Uint8List.fromList([1, 2, 3]));
        expect(firstDoc['nan'], isNaN);
        expect((firstDoc['negZero']! as double).isNegative, isTrue);
        expect(identical(firstDoc['ts'], commitTsPlaceholder), isTrue);

        // Now send a >64KB chunked transition (each chunk <64KB, assembled >64KB)
        // immediately followed by another small transition.
        final chunkedTransition = transition(
          startVersion: stateVersion(querySet: qsVersion, ts: 20),
          endVersion: stateVersion(querySet: qsVersion, ts: 30),
          modifications: [_queryUpdated(qLarge, largeDocs)],
        ).json;
        final chunkedText = jsonEncode(chunkedTransition);
        final mid = chunkedText.length ~/ 2;
        final afterChunked = transition(
          startVersion: stateVersion(querySet: qsVersion, ts: 30),
          endVersion: stateVersion(querySet: qsVersion, ts: 40),
          modifications: [_queryUpdated(qSmall, 'after-chunked')],
        ).json;

        server
          ..send({
            'type': 'TransitionChunk',
            'chunk': chunkedText.substring(0, mid),
            'partNumber': 0,
            'totalParts': 2,
            'transitionId': 'big-chunk',
          })
          ..send({
            'type': 'TransitionChunk',
            'chunk': chunkedText.substring(mid),
            'partNumber': 1,
            'totalParts': 2,
            'transitionId': 'big-chunk',
          })
          ..send(afterChunked);

        await _waitFor(
          () =>
              client.localQueryResultByToken(subSmall.queryToken)?.value ==
              'after-chunked',
        );
        expect(transitionVersions, [10, 20, 30, 40]);

        // Send another >64KB transition and immediately close the client.
        server.send(
          transition(
            startVersion: stateVersion(querySet: qsVersion, ts: 40),
            endVersion: stateVersion(querySet: qsVersion, ts: 50),
            modifications: [_queryUpdated(qLarge, largeDocs)],
          ).json,
        );
        await client.close();

        subLarge.unsubscribe();
        subSmall.unsubscribe();
      } finally {
        await client.close();
        await server.close();
      }
    });

    test('incremental O(K) transitions stay consistent across steady updates, '
        'unsubscribes, optimistic updates, failures, and reconnects', () async {
      final server = await LoopbackConvexServer.start();
      final notified = <List<QueryToken>>[];
      final client = BaseConvexClient(
        server.address,
        notified.add,
        BaseConvexClientOptions(logger: instantiateNoopLogger()),
      );
      try {
        final subs = [
          for (var i = 0; i < 15; i++)
            client.subscribe('items:get', {'i': i.toDouble()}),
        ];

        await server.receiveWhere((m) => m['type'] == 'Connect');
        final initQs = await server.receiveWhere(
          (m) => m['type'] == 'ModifyQuerySet',
        );
        final queryIds = [
          for (final mod in (initQs['modifications']! as List).cast<JsonMap>())
            mod['queryId']! as int,
        ];
        var qsVersion = initQs['newVersion']! as int;

        // Initial full load of all 15 queries.
        server.send(
          transition(
            startVersion: stateVersion(ts: 0),
            endVersion: stateVersion(querySet: qsVersion, ts: 1),
            modifications: [
              for (var i = 0; i < subs.length; i++)
                _queryUpdated(queryIds[i], 'v0-$i'),
            ],
          ).json,
        );
        await _waitFor(() => notified.length == 1);
        expect(notified.last, hasLength(15));

        // Incremental O(1) steady-state update to query 3 only.
        server.send(
          transition(
            startVersion: stateVersion(querySet: qsVersion, ts: 1),
            endVersion: stateVersion(querySet: qsVersion, ts: 2),
            modifications: [_queryUpdated(queryIds[3], 'v1-3')],
          ).json,
        );
        await _waitFor(() => notified.length == 2);
        expect(notified.last, [subs[3].queryToken]);
        expect(
          client.localQueryResultByToken(subs[3].queryToken)?.value,
          'v1-3',
        );
        expect(
          client.localQueryResultByToken(subs[0].queryToken)?.value,
          'v0-0',
        );

        // Unsubscribe query 5 -> next transition drops it from local cache.
        subs[5].unsubscribe();
        final removeMsg = await server.receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              ((m['modifications']! as List).single as JsonMap)['type'] ==
                  'Remove',
        );
        final prevQs = qsVersion;
        qsVersion = removeMsg['newVersion']! as int;
        server.send(
          transition(
            startVersion: stateVersion(querySet: prevQs, ts: 2),
            endVersion: stateVersion(querySet: qsVersion, ts: 3),
            modifications: [_queryUpdated(queryIds[4], 'v1-4')],
          ).json,
        );
        await _waitFor(() => notified.length == 3);
        expect(notified.last, [subs[4].queryToken]);
        expect(client.hasLocalQueryResultByToken(subs[5].queryToken), isFalse);
        expect(
          client.localQueryResultByToken(subs[4].queryToken)?.value,
          'v1-4',
        );

        // Apply optimistic update on query 0, then drop via failed mutation.
        final failedMut = client.mutation(
          'items:fail',
          noArgs,
          optimisticUpdate: (store, _) {
            store.setQuery(
              anyQuery('items:get'),
              {'i': 0.0},
              (value: 'optimistic-0'),
            );
          },
        );
        final mutReq = await server.receiveWhere(
          (m) => m['type'] == 'Mutation',
        );
        expect(
          client.localQueryResultByToken(subs[0].queryToken)?.value,
          'optimistic-0',
        );
        server.send({
          'type': 'MutationResponse',
          'requestId': mutReq['requestId'],
          'success': false,
          'result': 'boom',
          'logLines': <String>[],
        });
        await expectLater(failedMut, throwsException);
        expect(
          client.localQueryResultByToken(subs[0].queryToken)?.value,
          'v0-0',
        );

        // Next steady-state transition returns to incremental path cleanly.
        final countBefore = notified.length;
        server.send(
          transition(
            startVersion: stateVersion(querySet: qsVersion, ts: 3),
            endVersion: stateVersion(querySet: qsVersion, ts: 4),
            modifications: [_queryUpdated(queryIds[7], 'v1-7')],
          ).json,
        );
        await _waitFor(() => notified.length == countBefore + 1);
        expect(notified.last, [subs[7].queryToken]);
        expect(
          client.localQueryResultByToken(subs[7].queryToken)?.value,
          'v1-7',
        );
      } finally {
        await client.close();
        await server.close();
      }
    });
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

    test('large (>64KB) HTTP query response decodes via fused UTF-8 on worker '
        'isolate with rich Convex values', () async {
      final largePayload = [
        for (var i = 0; i < 400; i++)
          {
            '_id': 'http_doc_$i',
            'idx': i,
            'big': {r'$integer': bigIntToBase64(500000000000 + i)},
            'bytes': {r'$bytes': 'AQID'},
            'body': 'UTF-8 café 🚀 #$i ${'z' * 120}',
          },
      ];
      final server = await LoopbackConvexServer.start(
        httpHandler: (req) async {
          if (req.path == '/api/query') {
            return (
              status: 200,
              body: {'status': 'success', 'value': largePayload},
            );
          }
          return (status: 404, body: {'error': 'unknown'});
        },
      );
      final httpClient = ConvexHttpClient(
        server.address,
        logger: instantiateNoopLogger(),
      );
      try {
        final listRef =
            makeFunctionReference<QueryType, Map<String, Value>, List<Object?>>(
              'bulk:httpList',
            );
        final result = await httpClient.query(listRef, {'limit': 400.0});
        expect(result, hasLength(400));
        final first = result.first! as Map<String, Object?>;
        expect(first['idx'], isA<double>());
        expect(first['big'], 500000000000);
        expect(first['bytes'], Uint8List.fromList([1, 2, 3]));
        expect(first['body'], contains('UTF-8 café 🚀 #0'));
      } finally {
        httpClient.close();
        await server.close();
      }
    });
  });
}
