import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/pairing.dart';
import 'package:minerva/remote/phone_keys.dart';
import 'package:minerva/remote/protocol.dart';
import 'package:minerva/remote/remote_link.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/store/store.dart';

/// A local relay like relay/main.go: rooms by bearer token, one socket per role, frames passed
/// verbatim to the other side, and {"t":"peer"} notices when the other side comes or goes.
class _Relay {
  late final HttpServer server;
  final rooms = <String, Map<String, WebSocket>>{};

  String get url => 'ws://127.0.0.1:${server.port}';

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final role = req.uri.queryParameters['role']!;
      final room = req.headers.value('authorization')!;
      final ws = await WebSocketTransformer.upgrade(req);
      final sockets = rooms.putIfAbsent(room, () => {});
      unawaited(sockets[role]?.close(4000, 'replaced'));
      sockets[role] = ws;
      final otherRole = role == 'host' ? 'remote' : 'host';
      final other = sockets[otherRole];
      ws.add('{"t":"peer","up":${other != null}}');
      other?.add('{"t":"peer","up":true}');
      ws.listen((frame) => sockets[otherRole]?.add(frame), onDone: () {
        if (sockets[role] != ws) return;
        sockets.remove(role);
        sockets[otherRole]?.add('{"t":"peer","up":false}');
      });
    });
  }

  Future<void> stop() => server.close(force: true);
}

Future<void> _until(bool Function() ok, [String what = 'condition']) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!ok()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  group('pairing link', () {
    test('a one-time link round-trips; bad links are refused', () {
      final key = RemoteProtocol.newKey();
      final link = RemoteProtocol.pairingLink('wss://relay.example.com', key, once: true);
      final p = RemoteProtocol.parsePairingLink(link)!;
      expect(p.relay, 'wss://relay.example.com');
      expect(p.key, key);
      expect(p.once, isTrue);
      expect(RemoteProtocol.parsePairingLink(RemoteProtocol.pairingLink('wss://r.example', key))!.once, isFalse);
      // Short keys, other schemes and relays without a host.
      expect(RemoteProtocol.parsePairingLink(RemoteProtocol.pairingLink('wss://r.example', 'short')), isNull);
      expect(RemoteProtocol.parsePairingLink(RemoteProtocol.pairingLink('https://r.example', key)), isNull);
      expect(RemoteProtocol.parsePairingLink(RemoteProtocol.pairingLink('wss://', key)), isNull);
      expect(RemoteProtocol.parsePairingLink('https://pair?r=wss://r.example&k=$key'), isNull);
      expect(RemoteProtocol.isDefaultRelay(RemoteProtocol.defaultRelay), isTrue);
      expect(RemoteProtocol.isDefaultRelay('wss://evil.example'), isFalse);
      expect(PairingHost.formatCode('a1b2c3d4'), 'A1B2 C3D4');
    });
  });

  group('pairing room', () {
    late _Relay relay;
    setUp(() async {
      relay = _Relay();
      await relay.start();
    });
    tearDown(() => relay.stop());

    test('the phone gets its device key only once the user allows it, over the shown code', () async {
      String? hostKey;
      final host = PairingHost(relay: relay.url, onPaired: (k, platform) async => hostKey = k);
      final linkInfo = RemoteProtocol.parsePairingLink(host.link)!;
      expect(linkInfo.once, isTrue);

      String? phoneKey;
      final phone = PairingClient(relay: relay.url, key: linkInfo.key, onPaired: (k) async => phoneKey = k);
      await _until(() => host.state == PairingState.asking, 'the request');
      await _until(() => phone.code != null, 'the code on the phone');
      expect(host.request!.code, phone.code);
      expect(host.request!.platform, Platform.operatingSystem);
      // Nothing yet: the user has not allowed it.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(phoneKey, isNull);
      expect(hostKey, isNull);

      await host.allow();
      await _until(() => phone.outcome == PairingOutcome.paired, 'the key on the phone');
      expect(phoneKey, isNotNull);
      expect(phoneKey, hostKey);
      expect(phoneKey, isNot(linkInfo.key));
      expect(host.state, PairingState.paired);

      // The device key opens the devices' own room.
      final h = RemoteLink(relay: relay.url, key: hostKey!, role: 'host')..start();
      final r = RemoteLink(relay: relay.url, key: phoneKey!, role: 'remote')..start();
      await _until(() => h.peerUp && r.peerUp, 'the device room');
      await h.close();
      await r.close();
      phone.dispose();
      await host.close();
    });

    test('a refused phone is told, gets nothing, and the QR code changes', () async {
      var allowed = false;
      final host = PairingHost(relay: relay.url, onPaired: (k, p) async => allowed = true);
      final first = host.link;
      String? phoneKey;
      final phone = PairingClient(
        relay: relay.url,
        key: RemoteProtocol.parsePairingLink(first)!.key,
        onPaired: (k) async => phoneKey = k,
      );
      await _until(() => host.state == PairingState.asking, 'the request');
      await host.deny();
      await _until(() => phone.outcome == PairingOutcome.denied, 'the refusal');
      expect(phoneKey, isNull);
      expect(allowed, isFalse);
      expect(host.state, PairingState.waiting);
      expect(host.link, isNot(first));
      // Allowing now does nothing: nobody is asking.
      await host.allow();
      expect(allowed, isFalse);
      phone.dispose();
      await host.close();
    });

    test('a phone with an old key from a closed dialog reaches nobody', () async {
      final host = PairingHost(relay: relay.url, onPaired: (k, p) async {});
      final key = RemoteProtocol.parsePairingLink(host.link)!.key;
      await _until(() => host.online, 'the host online');
      await host.close();
      final phone = PairingClient(relay: relay.url, key: key, onPaired: (k) async => fail('paired'));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(phone.code, isNull);
      expect(phone.outcome, PairingOutcome.waiting);
      phone.dispose();
    });
  });

  group('phone keys', () {
    late Directory tmp;
    late Store store;
    late MemorySecrets secrets;
    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-phone-keys');
      store = Store.memory(tmp.path);
      secrets = MemorySecrets();
    });
    tearDown(() => tmp.deleteSync(recursive: true));

    test('a key left in the store moves to the secret store and is marked shown', () async {
      final legacy = RemoteProtocol.newKey();
      store.set('remote_key', legacy);
      final keys = PhoneKeys(store, secrets);
      await keys.load();
      expect(keys.key, legacy);
      expect(store.get('remote_key'), isNull);
      expect(secrets.values['remote_key'], legacy);
      expect(keys.shown, isTrue);

      // It is replaced once the phone can take a new one.
      final next = keys.startRekey()!;
      expect(keys.startRekey(), isNull);
      expect(await keys.finishRekey(), next);
      expect(keys.key, next);
      expect(secrets.values['remote_key'], next);
      expect(keys.shown, isFalse);
      expect(keys.startRekey(), isNull);
    });

    test('a locked secret store leaves the phone unpaired and the old key where it was', () async {
      final legacy = RemoteProtocol.newKey();
      store.set('remote_key', legacy);
      secrets.locked = true;
      final keys = PhoneKeys(store, secrets);
      await keys.load();
      expect(keys.key, isNull);
      expect(store.get('remote_key'), legacy);
    });

    test('pairing and forgetting', () async {
      final keys = PhoneKeys(store, secrets);
      await keys.load();
      expect(keys.key, isNull);
      expect(keys.device, isNull);
      final k = RemoteProtocol.newKey();
      await keys.paired(k, 'android');
      expect(keys.key, k);
      expect(keys.shown, isFalse);
      expect(keys.device!.platform, 'android');
      expect(keys.startRekey(), isNull);
      await keys.forget();
      expect(keys.key, isNull);
      expect(secrets.values, isEmpty);
      expect(keys.device, isNull);
    });
  });
}
