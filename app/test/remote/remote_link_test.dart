import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/remote_link.dart';

/// A local relay that keeps one socket per role and, like the real one, closes the older socket
/// with 4000 when a newer one takes the role.
class _Relay {
  late final HttpServer server;
  final sockets = <String, WebSocket>{};
  int connections = 0;

  /// How long the first connection takes to be accepted.
  Duration firstDelay = Duration.zero;
  int _requests = 0;
  int closed = 0;

  String get url => 'ws://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final role = req.uri.queryParameters['role']!;
      if (_requests++ == 0) await Future<void>.delayed(firstDelay);
      final ws = await WebSocketTransformer.upgrade(req);
      connections++;
      final old = sockets[role];
      sockets[role] = ws;
      unawaited(old?.close(4000, 'replaced by a newer connection'));
      ws.listen((_) {}, onDone: () => closed++);
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  test('reconnect requests while a connection is in flight open one socket only', () async {
    final relay = _Relay();
    await relay.start();
    final link = RemoteLink(relay: relay.url, key: 'test pairing key', role: 'remote');
    // An assist launch: the app starts the link, then the listen request and the resume both ask
    // to reconnect before the first socket is up.
    link.start();
    link.reconnectNow();
    link.reconnectNow();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!link.online && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(relay.connections, 1);
    expect(link.online, isTrue);
    expect(link.lastError, isNull);
    await link.close();
    await relay.stop();
  });

  Future<void> until(bool Function() done) async {
    final deadline = DateTime.now().add(const Duration(seconds: 8));
    while (!done() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue);
  }

  for (final role in ['host', 'remote']) {
    test('a replaced $role ${role == 'host' ? 'comes back' : 'stays out'}', () async {
      final relay = _Relay();
      await relay.start();
      final link = RemoteLink(
          relay: relay.url, key: 'test pairing key', role: role, replacedRetry: const Duration(milliseconds: 200));
      link.start();
      await until(() => link.online);
      await relay.sockets[role]!.close(4000, 'replaced by a newer connection');
      await until(() => !link.online);
      if (role == 'host') {
        await until(() => link.online && relay.connections == 2);
      } else {
        await Future<void>.delayed(const Duration(milliseconds: 600));
        expect(link.online, isFalse);
        expect(relay.connections, 1);
      }
      await link.close();
      await relay.stop();
    });
  }

  test('an attempt that opens after its timeout is closed', () async {
    final relay = _Relay()..firstDelay = const Duration(seconds: 2);
    await relay.start();
    final link = RemoteLink(
        relay: relay.url,
        key: 'test pairing key',
        role: 'host',
        connectTimeout: const Duration(milliseconds: 500),
        replacedRetry: const Duration(milliseconds: 200));
    link.start();
    await until(() => relay.connections >= 2 && relay.closed >= 1);
    await until(() => link.online);
    await link.close();
    await relay.stop();
  });
}
