import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:re_convex/re_convex.dart';
import 'package:re_convex_example/convex/api.dart';
import 'package:re_convex_example/data/message_repository.dart';

String _ts(int value) {
  final bytes = ByteData(8)..setUint64(0, value, Endian.little);
  return base64.encode(bytes.buffer.asUint8List());
}

Map<String, Object?> _version({
  required int querySet,
  required int ts,
  int identity = 0,
}) => {'querySet': querySet, 'ts': _ts(ts), 'identity': identity};

Map<String, Object?> _transition({
  required Map<String, Object?> start,
  required Map<String, Object?> end,
  required List<Map<String, Object?>> modifications,
}) => {
  'type': 'Transition',
  'startVersion': start,
  'endVersion': end,
  'modifications': modifications,
};

Map<String, Object?> _updated(int queryId, Object? value) => {
  'type': 'QueryUpdated',
  'queryId': queryId,
  'value': value,
  'logLines': <String>[],
  'journal': null,
};

void main() {
  test(
    'generated api and MessageRepository work end-to-end over a real WebSocket',
    () async {
      final server = await io.HttpServer.bind(
        io.InternetAddress.loopbackIPv4,
        0,
      );
      io.WebSocket? serverSocket;
      StreamSubscription<Object?>? socketSub;
      final received = <Map<String, Object?>>[];
      final waiters = <Completer<Map<String, Object?>>>[];

      server.listen((request) async {
        serverSocket = await io.WebSocketTransformer.upgrade(request);
        socketSub = serverSocket!.listen((data) {
          if (data is! String) return;
          final msg = jsonDecode(data) as Map<String, Object?>;
          if (waiters.isNotEmpty) {
            waiters.removeAt(0).complete(msg);
          } else {
            received.add(msg);
          }
        });
      });

      Future<Map<String, Object?>> nextMessage() {
        if (received.isNotEmpty) return Future.value(received.removeAt(0));
        final completer = Completer<Map<String, Object?>>();
        waiters.add(completer);
        return completer.future.timeout(const Duration(seconds: 5));
      }

      Future<Map<String, Object?>> receiveWhere(
        bool Function(Map<String, Object?> msg) test,
      ) async {
        while (true) {
          final msg = await nextMessage();
          if (test(msg)) return msg;
        }
      }

      void send(Map<String, Object?> message) =>
          serverSocket!.add(jsonEncode(message));

      final client = ConvexReactClient(
        'http://127.0.0.1:${server.port}',
        ConvexReactClientOptions(logger: instantiateNoopLogger()),
      );
      final repo = MessageRepository(client);
      StreamSubscription<List<MessagesDoc>>? latestSub;

      try {
        // 1. Stream typed MessagesDoc pages via MessageRepository.watchLatest.
        const channel = ChannelsId('general');
        final pages = <List<MessagesDoc>>[];
        final firstPage = Completer<void>();
        final optimisticPage = Completer<void>();
        final committedPage = Completer<void>();

        latestSub = repo.watchLatest(channel).listen((docs) {
          pages.add(docs);
          if (docs.length == 1 && !firstPage.isCompleted) {
            firstPage.complete();
          } else if (docs.length == 2 &&
              docs.first.id == 'optimistic' &&
              !optimisticPage.isCompleted) {
            optimisticPage.complete();
          } else if (docs.length == 2 &&
              docs.first.id == 'm2' &&
              !committedPage.isCompleted) {
            committedPage.complete();
          }
        });

        await receiveWhere((m) => m['type'] == 'Connect');
        final addList = await receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).isNotEmpty,
        );
        final listQId =
            ((addList['modifications']! as List).single
                    as Map<String, Object?>)['queryId']!
                as int;
        final qsVer = addList['newVersion']! as int;

        Map<String, Object?> wireMessage({
          required String id,
          required String body,
          required Map<String, Object?> content,
          String? status,
          Map<String, Object?>? reactions,
        }) => {
          '_id': id,
          '_creationTime': 100.0,
          'author': 'u1',
          'body': body,
          'channel': 'general',
          'content': content,
          'tags': ['news'],
          'status': ?status,
          'reactions': ?reactions,
        };

        final initialDoc = wireMessage(
          id: 'm1',
          body: 'hello',
          content: {'kind': 'text', 'text': 'hello'},
          status: 'sent',
          reactions: {'like': convexToJson(5)},
        );
        send(
          _transition(
            start: _version(querySet: 0, ts: 0),
            end: _version(querySet: qsVer, ts: 10),
            modifications: [
              _updated(listQId, {
                'page': [initialDoc],
                'isDone': true,
                'continueCursor': 'end',
              }),
            ],
          ),
        );

        await firstPage.future.timeout(const Duration(seconds: 5));
        expect(pages.last.single.id, 'm1');
        expect(pages.last.single.content.asText?.text, 'hello');
        expect(pages.last.single.status, MessagesDocStatus.sent);
        expect(pages.last.single.reactions, {'like': 5});

        // 2. MessageRepository.send applies optimistic insertAtTop immediately,
        // then reconciles once the server commits.
        final sendFuture = repo.send(channel, 'world');
        await optimisticPage.future.timeout(const Duration(seconds: 5));
        expect(pages.last.first.id, 'optimistic');
        expect(pages.last.first.body, 'world');

        final mutMsg = await receiveWhere((m) => m['type'] == 'Mutation');
        expect(mutMsg['udfPath'], 'messages:send');
        final reqId = mutMsg['requestId']! as int;
        final committedDoc = wireMessage(
          id: 'm2',
          body: 'world',
          content: {'kind': 'image', 'url': 'https://example.com/1.png'},
          status: 'future-status',
        );
        send({
          'type': 'MutationResponse',
          'requestId': reqId,
          'success': true,
          'result': 'm2',
          'ts': _ts(20),
          'logLines': <String>[],
        });
        send(
          _transition(
            start: _version(querySet: qsVer, ts: 10),
            end: _version(querySet: qsVer, ts: 20),
            modifications: [
              _updated(listQId, {
                'page': [committedDoc, initialDoc],
                'isDone': true,
                'continueCursor': 'end',
              }),
            ],
          ),
        );

        expect(await sendFuture, const MessagesId('m2'));
        await committedPage.future.timeout(const Duration(seconds: 5));
        expect(
          pages.last.first.content.asImage?.url,
          'https://example.com/1.png',
        );
        // Unknown string literals pass through safely.
        expect(pages.last.first.status, 'future-status');

        // 3. One-shot int64 count, default-export list decoder, and nested matrix decoder.
        final countFuture = repo.count();
        final channelsFuture = client.query(
          api.channels.default_,
          const ChannelsDefaultArgs(),
        );
        final matrixFuture = client.query(
          api.matrix.get,
          MatrixGetArgs(size: 2),
        );

        final addCount = await receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) =>
                    (mod as Map<String, Object?>)['udfPath'] ==
                    'messages:count',
              ),
        );
        final addChannels = await receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) =>
                    (mod as Map<String, Object?>)['udfPath'] ==
                    'channels:default',
              ),
        );
        final addMatrix = await receiveWhere(
          (m) =>
              m['type'] == 'ModifyQuerySet' &&
              (m['modifications']! as List).any(
                (mod) =>
                    (mod as Map<String, Object?>)['udfPath'] == 'matrix:get',
              ),
        );

        final countQId =
            ((addCount['modifications']! as List).single
                    as Map<String, Object?>)['queryId']!
                as int;
        final channelsQId =
            ((addChannels['modifications']! as List).single
                    as Map<String, Object?>)['queryId']!
                as int;
        final matrixQId =
            ((addMatrix['modifications']! as List).single
                    as Map<String, Object?>)['queryId']!
                as int;
        final nextQsVer = addMatrix['newVersion']! as int;

        send(
          _transition(
            start: _version(querySet: qsVer, ts: 20),
            end: _version(querySet: nextQsVer, ts: 30),
            modifications: [
              _updated(countQId, convexToJson(42)),
              _updated(channelsQId, [
                {'_id': 'c1', '_creationTime': 1.0, 'name': 'general'},
              ]),
              _updated(matrixQId, [
                [1, 2],
                [3, 4],
              ]),
            ],
          ),
        );

        expect(await countFuture, 42);
        final channels = await channelsFuture;
        expect(channels.single.id, const ChannelsId('c1'));
        expect(channels.single.name, 'general');
        expect(await matrixFuture, [
          [1.0, 2.0],
          [3.0, 4.0],
        ]);

        // 4. Optional-nullable args preserve explicit null vs omitted field.
        final profileFuture = client.mutation(
          api.users.updateProfile,
          UsersUpdateProfileArgs(nickname: (value: null)),
        );
        final profileMut = await receiveWhere((m) => m['type'] == 'Mutation');
        expect(profileMut['udfPath'], 'users:updateProfile');
        expect(profileMut['args'], [
          {'nickname': null},
        ]);
        send({
          'type': 'MutationResponse',
          'requestId': profileMut['requestId'],
          'success': true,
          'result': null,
          'ts': _ts(40),
          'logLines': <String>[],
        });
        final latestQsVer =
            nextQsVer + 3; // 3 one-shot queries unsubscribed above
        send(
          _transition(
            start: _version(querySet: nextQsVer, ts: 30),
            end: _version(querySet: latestQsVer, ts: 40),
            modifications: const [],
          ),
        );
        expect(await profileFuture, isNull);
      } finally {
        await latestSub?.cancel();
        await client.close();
        await socketSub?.cancel();
        await serverSocket?.close();
        await server.close(force: true);
      }
    },
  );
}
