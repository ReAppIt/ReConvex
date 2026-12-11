@Tags(['widget'])
library;

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_convex/re_convex.dart';
import 'package:re_convex/src/browser/sync/protocol.dart' show JsonMap;
import 'package:re_convex/src/flutter/use_paginated_query.dart'
    show resetPaginationId;
import 'package:re_convex/src/flutter/use_paginated_query2.dart'
    show resetPaginationId2;

import '../support/client_node_test_helpers.dart';
import '../support/fakes.dart';
import '../support/jwt.dart';

class _ProviderScope extends InheritedWidget {
  const _ProviderScope({required this.state, required super.child});

  final ConvexAuthProviderState state;

  @override
  bool updateShouldNotify(_ProviderScope oldWidget) => state != oldWidget.state;
}

ConvexAuthProviderState _useScopeAuth() =>
    useContext().dependOnInheritedWidgetOfExactType<_ProviderScope>()!.state;

List<JsonMap> _drain(InMemoryWebSocket ws) => [
  for (var m = ws.tryReceive(); m != null; m = ws.tryReceive()) m,
];

Future<void> _deliver(
  WidgetTester tester,
  InMemoryWebSocket ws,
  JsonMap message,
) async {
  ws.send(message);
  await tester.pump();
  await tester.pump();
}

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

final _notesListQuery =
    makeFunctionReference<QueryType, Map<String, Value>, List<Object?>>(
      'notes:list',
    );
final _notesAddMutation =
    makeFunctionReference<MutationType, Map<String, Value>, String>(
      'notes:add',
    );
final _paginatedNotesQuery =
    makeFunctionReference<
      QueryType,
      Map<String, Value>,
      PaginationResult<Map<String, Value>>
    >('notes:paginated');

class _AuthenticatedNotes extends HookWidget {
  const _AuthenticatedNotes({required this.onReady});

  final void Function(ReactMutation<Map<String, Value>, String> add) onReady;

  @override
  Widget build(BuildContext context) {
    final notes = useQuery(_notesListQuery, const {'folder': 'inbox'});
    final add = useMutation(_notesAddMutation).withOptimisticUpdate((
      store,
      args,
    ) {
      final current = store.getQuery(_notesListQuery, const {
        'folder': 'inbox',
      });
      if (current != null) {
        store.setQuery(
          _notesListQuery,
          const {'folder': 'inbox'},
          (value: [...current.value, args['title']]),
        );
      }
    });
    onReady(add);
    if (notes == null) {
      return const Text('notes:loading', textDirection: TextDirection.ltr);
    }
    return Text(
      'notes:${notes.value.join(",")}',
      textDirection: TextDirection.ltr,
    );
  }
}

void main() {
  testWidgets(
    'ConvexProviderWithAuth full lifecycle: loading -> unauthenticated -> '
    'sign-in -> live query + optimistic mutation -> AuthRefreshing -> '
    'sign-out unsubscribes before clearAuth',
    (tester) async {
      final ws = InMemoryWebSocket();
      final client = ConvexReactClient(
        ws.address,
        ConvexReactClientOptions(
          webSocketConstructor: ws.webSocketConstructor,
          logger: instantiateNoopLogger(),
        ),
      );
      ReactMutation<Map<String, Value>, String>? addMutation;

      Widget buildApp(ConvexAuthProviderState state) => _ProviderScope(
        state: state,
        child: ConvexProviderWithAuth(
          client: client,
          useAuth: _useScopeAuth,
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              children: [
                const AuthLoading(child: Text('gate:loading')),
                const Unauthenticated(child: Text('gate:unauthenticated')),
                const AuthRefreshing(child: Text('gate:refreshing')),
                Authenticated(
                  child: _AuthenticatedNotes(
                    onReady: (add) => addMutation = add,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      Future<String?> noToken({required bool forceRefreshToken}) async => null;

      // 1. Boot in loading state.
      await tester.pumpWidget(
        buildApp(
          ConvexAuthProviderState(
            isLoading: true,
            isAuthenticated: false,
            fetchAccessToken: noToken,
          ),
        ),
      );
      expect(find.text('gate:loading'), findsOneWidget);
      expect(find.text('gate:unauthenticated'), findsNothing);

      // 2. Finish loading unauthenticated without triggering build-phase crash.
      await tester.pumpWidget(
        buildApp(
          ConvexAuthProviderState(
            isLoading: false,
            isAuthenticated: false,
            fetchAccessToken: noToken,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('gate:unauthenticated'), findsOneWidget);
      expect(find.text('gate:loading'), findsNothing);

      // 3. Sign in: provide JWT and confirm via server transition.
      final token1 = jwtEncode({'iat': 1700000000, 'exp': 1700003600});
      final token2 = jwtEncode({'iat': 1700000001, 'exp': 1700007200, 'v': 2});
      final token3 = jwtEncode({'iat': 1700000002, 'exp': 1700010800, 'v': 3});
      var forceRefreshCount = 0;
      Completer<String?>? refreshGate;

      Future<String?> fetchToken({required bool forceRefreshToken}) async {
        if (!forceRefreshToken) return token1;
        forceRefreshCount++;
        if (forceRefreshCount == 1) return token2;
        return refreshGate!.future;
      }

      await tester.pumpWidget(
        buildApp(
          ConvexAuthProviderState(
            isLoading: false,
            isAuthenticated: true,
            fetchAccessToken: fetchToken,
          ),
        ),
      );
      await tester.pump();
      final sentAfterSignIn = _drain(ws);
      final auth1 = sentAfterSignIn.firstWhere(
        (m) => m['type'] == 'Authenticate',
      );
      expect(auth1['value'], token1);

      // Confirm token1 -> Authenticated mounts and subscribes to notes:list.
      await _deliver(
        tester,
        ws,
        transition(
          startVersion: stateVersion(ts: 0, identity: 0),
          endVersion: stateVersion(querySet: 1, ts: 1, identity: 1),
        ).json,
      );

      expect(find.text('notes:loading'), findsOneWidget);
      final afterAuth = _drain(ws);
      // Preemptive refresh sent token2, and Authenticated subscribed notes:list.
      final addMsg = afterAuth.firstWhere(
        (m) =>
            m['type'] == 'ModifyQuerySet' &&
            (m['modifications']! as List).any(
              (mod) => (mod as JsonMap)['type'] == 'Add',
            ),
      );
      final addMod = (addMsg['modifications']! as List).single as JsonMap;
      final queryId = addMod['queryId']! as int;
      final qsVer = addMsg['newVersion']! as int;
      expect(addMod['udfPath'], 'notes:list');

      // Confirm token2 and deliver initial notes list.
      await _deliver(
        tester,
        ws,
        transition(
          startVersion: stateVersion(querySet: 1, ts: 1, identity: 1),
          endVersion: stateVersion(querySet: qsVer, ts: 10, identity: 2),
          modifications: [
            queryUpdated(queryId, ['first']),
          ],
        ).json,
      );
      expect(find.text('notes:first'), findsOneWidget);

      // 4. Optimistic mutation updates UI immediately, then reconciles on commit.
      final mutFuture = addMutation!({'title': 'draft'});
      await tester.pump();
      expect(find.text('notes:first,draft'), findsOneWidget);

      final mutMsg = _drain(ws).firstWhere((m) => m['type'] == 'Mutation');
      final reqId = mutMsg['requestId']! as int;
      ws.send(mutationSuccess(reqId, result: 'id-2', ts: 20));
      await _deliver(
        tester,
        ws,
        transition(
          startVersion: stateVersion(querySet: qsVer, ts: 10, identity: 2),
          endVersion: stateVersion(querySet: qsVer, ts: 20, identity: 2),
          modifications: [
            queryUpdated(queryId, ['first', 'saved']),
          ],
        ).json,
      );
      expect(await mutFuture, 'id-2');
      expect(find.text('notes:first,saved'), findsOneWidget);

      // 5. Server rejects token -> AuthRefreshing gate displays until confirmed.
      refreshGate = Completer<String?>();
      await _deliver(tester, ws, {
        'type': 'AuthError',
        'error': 'Token expired',
        'baseVersion': 1,
        'authUpdateAttempted': false,
      });
      expect(find.text('gate:refreshing'), findsOneWidget);
      expect(find.text('notes:first,saved'), findsOneWidget);

      refreshGate.complete(token3);
      await tester.pump();
      await tester.pump();
      final afterRefresh = _drain(ws);
      expect(
        afterRefresh.any(
          (m) => m['type'] == 'Authenticate' && m['value'] == token3,
        ),
        isTrue,
      );

      // Confirm refreshed identity on restarted socket.
      await _deliver(
        tester,
        ws,
        transition(
          startVersion: stateVersion(ts: 0, identity: 0),
          endVersion: stateVersion(querySet: 1, ts: 30, identity: 1),
          modifications: [
            queryUpdated(queryId, ['first', 'saved']),
          ],
        ).json,
      );
      expect(find.text('gate:refreshing'), findsNothing);

      // 6. Sign out: Authenticated unmounts and removes its query BEFORE
      // post-frame clearAuth() sends Authenticate(None).
      await tester.pumpWidget(
        buildApp(
          ConvexAuthProviderState(
            isLoading: false,
            isAuthenticated: false,
            fetchAccessToken: noToken,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('gate:unauthenticated'), findsOneWidget);
      expect(find.text('notes:first,saved'), findsNothing);

      // Post-frame effect clears auth.
      await tester.pump();
      final afterSignOut = _drain(ws);
      final removeIndex = afterSignOut.indexWhere(
        (m) =>
            m['type'] == 'ModifyQuerySet' &&
            (m['modifications']! as List).any(
              (mod) =>
                  (mod as JsonMap)['type'] == 'Remove' &&
                  mod['queryId'] == queryId,
            ),
      );
      final clearAuthIndex = afterSignOut.indexWhere(
        (m) => m['type'] == 'Authenticate' && m['tokenType'] == 'None',
      );
      expect(removeIndex, greaterThanOrEqualTo(0));
      expect(clearAuthIndex, greaterThan(removeIndex));

      await tester.pumpWidget(const SizedBox());
      await client.close();
    },
  );

  for (final (label, useExperimental) in [
    ('usePaginatedQuery', false),
    ('usePaginatedQuery_experimental', true),
  ]) {
    testWidgets(
      '$label realtime pagination: loadMore, split, optimistic insertAtPosition, '
      'and InvalidCursor auto-reset',
      (tester) async {
        resetPaginationId();
        resetPaginationId2();
        final ws = InMemoryWebSocket();
        final client = ConvexReactClient(
          ws.address,
          ConvexReactClientOptions(
            webSocketConstructor: ws.webSocketConstructor,
            logger: instantiateNoopLogger(),
          ),
        );
        UsePaginatedQueryResult<Map<String, Value>>? latest;

        await tester.pumpWidget(
          ConvexProvider(
            client: client,
            child: HookBuilder(
              builder: (context) {
                latest = useExperimental
                    ? usePaginatedQuery_experimental(_paginatedNotesQuery, {
                        'filter': {'tag': 'work'},
                      }, initialNumItems: 2)
                    : usePaginatedQuery(_paginatedNotesQuery, {
                        'filter': {'tag': 'work'},
                      }, initialNumItems: 2);
                return Directionality(
                  textDirection: TextDirection.ltr,
                  child: Text(
                    '${latest!.status.value}:'
                    '${latest!.results.map((r) => r['title']).join(",")}',
                  ),
                );
              },
            ),
          ),
        );

        await tester.pump();
        expect(find.text('LoadingFirstPage:'), findsOneWidget);

        // Find page 1 Add message.
        final initMsgs = _drain(ws);
        final add1Msg = initMsgs.firstWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) => (mod as JsonMap)['type'] == 'Add',
              ),
        );
        final q1 =
            ((add1Msg['modifications']! as List).single as JsonMap)['queryId']!
                as int;
        var qsVer = add1Msg['newVersion']! as int;
        var ts = 0;

        Future<void> sendTransition(List<JsonMap> mods, {int? nextQs}) async {
          final endQs = nextQs ?? qsVer;
          final endTs = ts + 10;
          await _deliver(
            tester,
            ws,
            transition(
              startVersion: stateVersion(querySet: qsVer, ts: ts),
              endVersion: stateVersion(querySet: endQs, ts: endTs),
              modifications: mods,
            ).json,
          );
          qsVer = endQs;
          ts = endTs;
        }

        // Page 1 arrives.
        await _deliver(
          tester,
          ws,
          transition(
            startVersion: stateVersion(ts: 0),
            endVersion: stateVersion(querySet: qsVer, ts: 10),
            modifications: [
              queryUpdated(
                q1,
                _page([
                  {'title': 'A', 'rank': 10.0},
                  {'title': 'C', 'rank': 30.0},
                ], continueCursor: 'c1'),
              ),
            ],
          ).json,
        );
        ts = 10;
        expect(find.text('CanLoadMore:A,C'), findsOneWidget);

        // Load page 2.
        latest!.loadMore(2);
        await tester.pump();
        await tester.pump();
        expect(find.text('LoadingMore:A,C'), findsOneWidget);

        final add2Msg = _drain(ws).firstWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) => (mod as JsonMap)['type'] == 'Add',
              ),
        );
        final q2 =
            ((add2Msg['modifications']! as List).single as JsonMap)['queryId']!
                as int;
        await sendTransition([
          queryUpdated(
            q2,
            _page(
              [
                {'title': 'D', 'rank': 40.0},
              ],
              continueCursor: 'c2',
              isDone: true,
            ),
          ),
        ], nextQs: add2Msg['newVersion']! as int);
        expect(find.text('Exhausted:A,C,D'), findsOneWidget);

        // Optimistic insertAtPosition with nested Map argsToMatch inserts 'B'
        // between 'A' and 'C' immediately.
        final mutFuture = client.mutation(
          anyMutation('notes:insert'),
          {'title': 'B', 'rank': 20.0},
          optimisticUpdate: (store, args) {
            insertAtPosition(
              paginatedQuery: _paginatedNotesQuery,
              sortOrder: SortOrder.asc,
              sortKeyFromItem: (item) => item['rank'],
              localQueryStore: store,
              item: {'title': args['title'], 'rank': args['rank']},
              argsToMatch: {
                'filter': {'tag': 'work'},
              },
            );
          },
        );
        await tester.pump();
        expect(find.text('Exhausted:A,B,C,D'), findsOneWidget);

        final mutMsg = _drain(ws).firstWhere((m) => m['type'] == 'Mutation');
        ws.send(
          mutationSuccess(
            mutMsg['requestId']! as int,
            result: null,
            ts: ts + 10,
          ),
        );
        await sendTransition([
          queryUpdated(
            q1,
            _page([
              {'title': 'A', 'rank': 10.0},
              {'title': 'B', 'rank': 20.0},
              {'title': 'C', 'rank': 30.0},
            ], continueCursor: 'c1'),
          ),
        ]);
        expect(await mutFuture, isNull);
        expect(find.text('Exhausted:A,B,C,D'), findsOneWidget);

        // Server signals InvalidCursor -> hook automatically resets pagination
        // and subscribes to a fresh first page (new pagination id).
        await sendTransition([
          {
            'type': 'QueryFailed',
            'queryId': q1,
            'errorMessage': 'InvalidCursor: cursor expired',
            'logLines': <String>[],
          },
        ]);
        await tester.pump();

        final resetMsgs = _drain(ws);
        final freshAdd = resetMsgs.firstWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) => (mod as JsonMap)['type'] == 'Add',
              ),
        );
        final freshMod =
            (freshAdd['modifications']! as List).firstWhere(
                  (mod) => (mod as JsonMap)['type'] == 'Add',
                )
                as JsonMap;
        final freshId = freshMod['queryId']! as int;
        final freshArgs = (freshMod['args']! as List).single as JsonMap;
        expect((freshArgs['paginationOpts']! as JsonMap)['cursor'], isNull);
        expect((freshArgs['paginationOpts']! as JsonMap)['id'], 2);

        final latestQs =
            resetMsgs
                    .where((m) => m['type'] == 'ModifyQuerySet')
                    .last['newVersion']!
                as int;
        await sendTransition([
          queryUpdated(
            freshId,
            _page(
              [
                {'title': 'Fresh', 'rank': 1.0},
              ],
              continueCursor: 'c-fresh',
              isDone: true,
            ),
          ),
        ], nextQs: latestQs);
        expect(find.text('Exhausted:Fresh'), findsOneWidget);

        await tester.pumpWidget(const SizedBox());
        await client.close();
      },
    );
  }

  testWidgets(
    'prewarmQuery, dynamic args/skip, useQuery_experimental error handling, '
    'and useConvexConnectionState rebuild tracking',
    (tester) async {
      final ws = InMemoryWebSocket();
      final client = ConvexReactClient(
        ws.address,
        ConvexReactClientOptions(
          webSocketConstructor: ws.webSocketConstructor,
          logger: instantiateNoopLogger(),
        ),
      );

      final itemQuery =
          makeFunctionReference<QueryType, Map<String, Value>, String>(
            'items:get',
          );

      // 1. Prewarm populates cache before the widget ever mounts.
      client.prewarmQuery(
        convexQueryOptions(query: itemQuery, args: const {'id': '1'}),
      );
      await tester.pump();
      final prewarmMsgs = _drain(ws);
      final addPrewarm = prewarmMsgs.firstWhere(
        (m) =>
            m['type'] == 'ModifyQuerySet' &&
            (m['modifications']! as List).any(
              (mod) => (mod as JsonMap)['type'] == 'Add',
            ),
      );
      final prewarmQId =
          ((addPrewarm['modifications']! as List).single as JsonMap)['queryId']!
              as int;
      var qsVer = addPrewarm['newVersion']! as int;
      ws.send(
        transition(
          startVersion: stateVersion(ts: 0),
          endVersion: stateVersion(querySet: qsVer, ts: 5),
          modifications: [queryUpdated(prewarmQId, 'prewarmed-value')],
        ).json,
      );
      await tester.pump();

      var selectedId = '1';
      var skip = false;
      var connBuildCount = 0;

      Widget buildWidget() => ConvexProvider(
        client: client,
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              HookBuilder(
                builder: (context) {
                  final res = useQuery_experimental(
                    query: itemQuery,
                    args: {'id': selectedId},
                    skip: skip,
                  );
                  return Text(switch (res) {
                    UseQueryPending() => 'status:pending',
                    UseQuerySuccess(:final data) => 'status:success:$data',
                    UseQueryError(:final error) => 'status:error:$error',
                  });
                },
              ),
              HookBuilder(
                builder: (context) {
                  connBuildCount++;
                  final conn = useConvexConnectionState();
                  return Text(
                    'ws:${conn.isWebSocketConnected}:mut:${conn.inflightMutations}',
                  );
                },
              ),
            ],
          ),
        ),
      );

      // First frame already shows prewarmed value with no pending flash!
      await tester.pumpWidget(buildWidget());
      expect(find.text('status:success:prewarmed-value'), findsOneWidget);
      expect(find.text('ws:true:mut:0'), findsOneWidget);

      // 2. Switch args -> subscribes to id=2, unsubscribes id=1 (prewarm
      // holds 1 ref until close/timeout, so id=2 sends Add).
      selectedId = '2';
      await tester.pumpWidget(buildWidget());
      expect(find.text('status:pending'), findsOneWidget);
      final buildsBeforeError = connBuildCount;
      final addId2 = _drain(ws).firstWhere(
        (m) =>
            m['type'] == 'ModifyQuerySet' &&
            (m['modifications']! as List).any(
              (mod) => (mod as JsonMap)['type'] == 'Add',
            ),
      );
      final q2 =
          ((addId2['modifications']! as List).single as JsonMap)['queryId']!
              as int;
      final prevQs = qsVer;
      qsVer = addId2['newVersion']! as int;

      // Server returns ConvexError -> rendered via UseQueryError without crash.
      await _deliver(
        tester,
        ws,
        transition(
          startVersion: stateVersion(querySet: prevQs, ts: 5),
          endVersion: stateVersion(querySet: qsVer, ts: 10),
          modifications: [
            {
              'type': 'QueryFailed',
              'queryId': q2,
              'errorMessage': 'Not found',
              'errorData': 'missing-2',
              'logLines': <String>[],
            },
          ],
        ).json,
      );
      expect(tester.takeException(), isNull);
      expect(find.textContaining('status:error:ConvexError:'), findsOneWidget);
      // Connection state did not change -> connection widget did not rebuild!
      expect(connBuildCount, buildsBeforeError);

      // 3. Flipping skip=true returns pending and removes id=2 subscription.
      skip = true;
      await tester.pumpWidget(buildWidget());
      expect(find.text('status:pending'), findsOneWidget);
      final skipMsgs = _drain(ws);
      expect(
        skipMsgs.any(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) =>
                    (mod as JsonMap)['type'] == 'Remove' &&
                    mod['queryId'] == q2,
              ),
        ),
        isTrue,
      );

      // 4. Starting a mutation updates inflightMutations in connection widget.
      unawaited(
        client
            .mutation(anyMutation('items:touch'), noArgs)
            .then((_) {}, onError: (_) {}),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('ws:true:mut:1'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await client.close();
    },
  );
}
