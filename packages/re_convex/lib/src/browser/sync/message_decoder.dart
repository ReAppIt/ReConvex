import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:re_convex/src/browser/sync/protocol.dart';
import 'package:re_convex/src/values/value.dart';

/// A decoded wire server message and whether its embedded Convex values were
/// already converted from JSON.
@internal
typedef DecodedWireMessage = ({JsonMap json, bool valuesDecoded});

/// Decodes [rawJson] and converts embedded Convex values in place.
///
/// Runs on the background decoder isolate for large payloads.
@internal
DecodedWireMessage decodeServerMessagePayload(String rawJson) {
  final raw = jsonDecode(rawJson);
  if (raw is! JsonMap) {
    throw FormatException(
      'Expected JSON object server message, got ${raw.runtimeType}',
    );
  }
  final message = parseServerMessage(raw);
  switch (message.type) {
    case 'Transition':
      final modifications = raw['modifications']! as List<Object?>;
      for (var i = 0; i < modifications.length; i++) {
        final mod = modifications[i]! as JsonMap;
        switch (mod['type']) {
          case 'QueryUpdated':
            mod['value'] = jsonToConvexOwned(mod['value']);
          case 'QueryFailed':
            if (mod.containsKey('errorData')) {
              mod['errorData'] = jsonToConvexOwned(mod['errorData']);
            }
        }
      }
      return (json: raw, valuesDecoded: true);
    case 'MutationResponse':
    case 'ActionResponse':
      if (raw['success'] == true) {
        raw['result'] = jsonToConvexOwned(raw['result']);
      } else if (raw.containsKey('errorData')) {
        raw['errorData'] = jsonToConvexOwned(raw['errorData']);
      }
      return (json: raw, valuesDecoded: true);
    default:
      return (json: raw, valuesDecoded: false);
  }
}

void _decoderWorkerEntry(SendPort mainPort) {
  final workerPort = ReceivePort();
  mainPort.send(workerPort.sendPort);
  workerPort.listen((Object? message) {
    if (message is! (int, String)) return;
    final (id, rawJson) = message;
    try {
      final result = decodeServerMessagePayload(rawJson);
      mainPort.send((id, result.json, result.valuesDecoded, null, null));
    } on Object catch (error, stackTrace) {
      try {
        mainPort.send((id, null, false, error, stackTrace));
      } on Object catch (_) {
        mainPort.send((id, null, false, FormatException('$error'), null));
      }
    }
  });
}

/// Lazily spawned persistent worker isolate for decoding large WebSocket
/// payloads off the UI thread.
@internal
final class MessageDecodeWorker {
  /// Minimum wire payload length (in UTF-16 code units) decoded off-thread.
  static const int isolateThreshold = 64 * 1024;

  ReceivePort? _receivePort;
  Isolate? _isolate;
  Completer<SendPort?>? _readyCompleter;
  Future<SendPort?>? _sendPortFuture;
  int _nextRequestId = 0;
  final Map<int, Completer<DecodedWireMessage?>> _pending = {};
  bool _disposed = false;

  /// Decodes [rawJson] on the worker isolate; returns `null` if [dispose] is
  /// called before decoding completes.
  Future<DecodedWireMessage?> decode(String rawJson) async {
    if (_disposed) return null;
    final sendPort = await _ensureWorker();
    if (sendPort == null || _disposed) return null;
    final id = _nextRequestId++;
    final completer = Completer<DecodedWireMessage?>();
    _pending[id] = completer;
    sendPort.send((id, rawJson));
    return completer.future;
  }

  Future<SendPort?> _ensureWorker() {
    final existing = _sendPortFuture;
    if (existing != null) return existing;
    if (_disposed) return Future.value();

    final ready = Completer<SendPort?>();
    _readyCompleter = ready;
    final port = ReceivePort();
    _receivePort = port;
    port.listen((Object? message) {
      if (message is SendPort) {
        if (!ready.isCompleted) {
          ready.complete(message);
        }
        return;
      }
      if (message is (int, JsonMap?, bool, Object?, StackTrace?)) {
        final (id, json, valuesDecoded, error, stackTrace) = message;
        final completer = _pending.remove(id);
        if (completer == null || completer.isCompleted) return;
        if (error != null) {
          completer.completeError(error, stackTrace ?? StackTrace.current);
        } else {
          completer.complete((json: json!, valuesDecoded: valuesDecoded));
        }
      }
    });

    final future = _spawnWorker(port, ready);
    _sendPortFuture = future;
    return future;
  }

  Future<SendPort?> _spawnWorker(
    ReceivePort port,
    Completer<SendPort?> ready,
  ) async {
    try {
      final isolate = await Isolate.spawn<SendPort>(
        _decoderWorkerEntry,
        port.sendPort,
        debugName: 're_convex_decoder',
      );
      if (_disposed) {
        isolate.kill(priority: Isolate.immediate);
        port.close();
        if (!ready.isCompleted) ready.complete(null);
        return null;
      }
      _isolate = isolate;
      return await ready.future;
    } on Object {
      if (identical(_receivePort, port)) {
        _receivePort = null;
        _readyCompleter = null;
        _sendPortFuture = null;
      }
      port.close();
      rethrow;
    }
  }

  /// Kills the worker isolate and resolves any pending decodes to `null`.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _receivePort?.close();
    _receivePort = null;
    final ready = _readyCompleter;
    _readyCompleter = null;
    if (ready != null && !ready.isCompleted) {
      ready.complete(null);
    }
    _sendPortFuture = null;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    }
    _pending.clear();
  }
}
