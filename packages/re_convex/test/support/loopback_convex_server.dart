import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:re_convex/src/browser/sync/protocol.dart';

/// A recorded HTTP request received by [LoopbackConvexServer].
typedef RecordedHttpRequest = ({
  String path,
  Map<String, String> headers,
  String body,
});

/// An HTTP response returned by a [LoopbackConvexServer] handler.
typedef LoopbackHttpResponse = ({int status, Object? body});

/// A real loopback `dart:io` server speaking the Convex WebSocket sync and HTTP
/// protocols for integration tests.
class LoopbackConvexServer {
  LoopbackConvexServer._(this._server, this._httpHandler) {
    _server.listen(_handleRequest);
  }

  /// Starts listening on an ephemeral loopback port.
  static Future<LoopbackConvexServer> start({
    FutureOr<LoopbackHttpResponse> Function(RecordedHttpRequest request)?
    httpHandler,
  }) async {
    final server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
    return LoopbackConvexServer._(server, httpHandler);
  }

  final io.HttpServer _server;
  final FutureOr<LoopbackHttpResponse> Function(RecordedHttpRequest request)?
  _httpHandler;

  final List<io.WebSocket> _sockets = [];
  final List<StreamSubscription<Object?>> _socketSubs = [];
  final List<Uri> connectedUris = [];
  final List<Map<String, String>> wsRequestHeaders = [];
  final List<RecordedHttpRequest> httpRequests = [];

  final List<JsonMap> _received = [];
  final List<Completer<JsonMap>> _waiters = [];
  final List<Completer<io.WebSocket>> _connectionWaiters = [];
  io.WebSocket? _currentSocket;

  /// The HTTP base address of this server, like `http://127.0.0.1:12345`.
  String get address => 'http://127.0.0.1:${_server.port}';

  /// How many WebSocket connections have been upgraded.
  int get connectionCount => connectedUris.length;

  /// Waits until at least [index] + 1 WebSocket connections have opened.
  Future<io.WebSocket> waitForConnection([int index = 0]) {
    if (_sockets.length > index) {
      return Future.value(_sockets[index]);
    }
    final completer = Completer<io.WebSocket>();
    _connectionWaiters.add(completer);
    return completer.future.timeout(const Duration(seconds: 5));
  }

  /// The next JSON message sent by any client WebSocket.
  Future<JsonMap> receive({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_received.isNotEmpty) {
      return _received.removeAt(0);
    }
    final completer = Completer<JsonMap>();
    _waiters.add(completer);
    return completer.future.timeout(timeout);
  }

  /// Reads messages until one matches [predicate] and returns it.
  Future<JsonMap> receiveWhere(
    bool Function(JsonMap message) predicate, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        throw TimeoutException('Timed out waiting for matching message');
      }
      final msg = await receive(timeout: remaining);
      if (predicate(msg)) return msg;
    }
  }

  /// Sends [message] on the current WebSocket connection.
  void send(JsonMap message) {
    _currentSocket!.add(jsonEncode(message));
  }

  /// Splits [transitionMessage] into [parts] `TransitionChunk` frames and sends
  /// them on the current WebSocket connection.
  void sendChunkedTransition(
    JsonMap transitionMessage, {
    required int parts,
    String transitionId = 'chunked-1',
  }) {
    final encoded = jsonEncode(transitionMessage);
    final chunkSize = (encoded.length / parts).ceil();
    for (var i = 0; i < parts; i++) {
      final start = i * chunkSize;
      final end = (start + chunkSize).clamp(0, encoded.length);
      send({
        'type': 'TransitionChunk',
        'chunk': start < encoded.length ? encoded.substring(start, end) : '',
        'partNumber': i,
        'totalParts': parts,
        'transitionId': transitionId,
      });
    }
  }

  /// Closes the current WebSocket connection from the server side.
  Future<void> closeSocket([int code = 1011, String reason = '']) async {
    final socket = _currentSocket;
    if (socket != null) {
      await socket.close(code, reason);
    }
  }

  Future<void> _handleRequest(io.HttpRequest request) async {
    if (io.WebSocketTransformer.isUpgradeRequest(request)) {
      connectedUris.add(request.uri);
      final headers = <String, String>{};
      request.headers.forEach((name, values) {
        headers[name.toLowerCase()] = values.join(', ');
      });
      wsRequestHeaders.add(headers);
      final socket = await io.WebSocketTransformer.upgrade(request);
      _sockets.add(socket);
      _currentSocket = socket;
      for (final waiter in _connectionWaiters.toList()) {
        if (!waiter.isCompleted) waiter.complete(socket);
      }
      _connectionWaiters.clear();
      _socketSubs.add(
        socket.listen((data) {
          if (data is! String) return;
          final decoded = jsonDecode(data) as JsonMap;
          if (_waiters.isNotEmpty) {
            _waiters.removeAt(0).complete(decoded);
          } else {
            _received.add(decoded);
          }
        }, onError: (Object _) {}),
      );
      return;
    }

    final body = await utf8.decoder.bind(request).join();
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(', ');
    });
    final recorded = (path: request.uri.path, headers: headers, body: body);
    httpRequests.add(recorded);

    final handler = _httpHandler;
    final response = handler == null
        ? (status: 404, body: {'error': 'Not found'})
        : await handler(recorded);
    request.response
      ..statusCode = response.status
      ..headers.contentType = io.ContentType.json
      ..write(
        response.body is String ? response.body : jsonEncode(response.body),
      );
    await request.response.close();
  }

  /// Closes every open socket and stops the server.
  Future<void> close() async {
    for (final sub in _socketSubs) {
      await sub.cancel();
    }
    _socketSubs.clear();
    for (final socket in _sockets) {
      try {
        await socket.close();
      } on Object catch (_) {}
    }
    _sockets.clear();
    await _server.close(force: true);
  }
}
