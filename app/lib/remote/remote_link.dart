import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'protocol.dart';
import 'secure_channel.dart';

/// One side's connection to the relay (see [RemoteProtocol]), with automatic reconnection and
/// end-to-end encryption ([SecureChannel]): the relay only gets a room token and ciphertext.
///
/// [peerUp] says whether the other side is connected and the encrypted session is up; [messages]
/// carries its JSON messages and [audio] its binary audio frames (kind, samples).
class RemoteLink extends ChangeNotifier {
  RemoteLink({
    required this.relay,
    required this.key,
    required this.role,
    this.connectTimeout = const Duration(seconds: 15),
    this.replacedRetry = const Duration(seconds: 30),
  });

  final Duration connectTimeout;

  /// How long a replaced host waits before it takes its room back.
  final Duration replacedRetry;

  final String relay;
  final String key;

  /// 'host' (the desktop) or 'remote' (the phone).
  final String role;

  final _messages = StreamController<Map<String, dynamic>>.broadcast();
  final _audio = StreamController<(int, Float32List)>.broadcast();

  WebSocket? _socket;
  SecureChannel? _channel;
  PairingSecrets? _secrets;
  Timer? _retry;
  int _failures = 0;
  bool _closed = false;
  bool _suspended = false;

  /// A connection attempt is in flight. A second one would open another socket with the same
  /// role, and the relay would close the first with "replaced" (an assist launch asks to
  /// reconnect from both the resume and the listen request).
  bool _connecting = false;

  /// Connected to the relay.
  bool get online => _socket != null;

  /// Temporarily disconnected (e.g. after a standalone Android assistant overlay closes) so the
  /// desktop can resume listening on its own mic; [resume] reconnects cleanly.
  bool get suspended => _suspended;

  /// The other side is connected too, through an established encrypted session.
  bool peerUp = false;

  /// Fingerprint of the current session keys (the same on both devices), or null.
  String? get sessionFingerprint => _channel?.fingerprint;

  /// Why the last connection attempt failed (for the UI), or null.
  String? lastError;

  Stream<Map<String, dynamic>> get messages => _messages.stream;
  Stream<(int, Float32List)> get audio => _audio.stream;

  void start() {
    _suspended = false;
    unawaited(_connect());
  }

  Future<void> _connect() async {
    if (_closed || _suspended || _socket != null || _connecting) return;
    _connecting = true;
    try {
      final secrets = _secrets ??= await PairingSecrets.derive(key);
      _channel ??= SecureChannel(
        role: role,
        psk: secrets.psk,
        transmit: (frame) => _socket?.add(frame),
        onUp: () => _peer(true),
        onDown: () => _peer(false),
        onMessage: _messages.add,
        onBinary: (frame) => _audio.add((frame[0], RemoteProtocol.decodeAudio(frame))),
        log: debugPrint,
      );
      final connecting = WebSocket.connect(
        RemoteProtocol.socketUri(relay, role).toString(),
        headers: {'Authorization': 'Bearer ${secrets.roomToken}'},
      );
      final WebSocket ws;
      try {
        ws = await connecting.timeout(connectTimeout);
      } on TimeoutException {
        // It may still open later (a Mac waking up): left open, it would hold this role in the
        // room, unread, and push out the connection in use.
        unawaited(connecting.then<void>((late) => late.close(), onError: (_) {}));
        rethrow;
      }
      if (_closed || _suspended) {
        await ws.close();
        return;
      }
      ws.pingInterval = const Duration(seconds: 20);
      _socket = ws;
      _failures = 0;
      lastError = null;
      notifyListeners();
      ws.listen(
        (frame) {
          if (_socket == ws) _channel!.receive(frame as Object);
        },
        onDone: () => _dropped(ws),
        onError: (Object e) => _dropped(ws, e),
        cancelOnError: true,
      );
    } catch (e) {
      if (!_suspended && !_closed) {
        lastError = '$e';
        _scheduleRetry();
        notifyListeners();
      }
    } finally {
      _connecting = false;
    }
  }

  void _peer(bool up) {
    peerUp = up;
    notifyListeners();
    _messages.add({'t': 'peer', 'up': up});
  }

  void _dropped(WebSocket ws, [Object? error]) {
    if (_socket != ws) return;
    _socket = null;
    _channel?.reset();
    if (_suspended || _closed) {
      notifyListeners();
      return;
    }
    if (ws.closeCode == 4000) {
      // Another phone took this role with the same key: do not fight over the room. A desktop's
      // key is its own, so there the newer connection was a stale attempt of ours: come back.
      lastError = 'replaced';
      debugPrint('remote link: replaced by a newer $role connection');
      if (role == 'host') {
        _retry?.cancel();
        _retry = Timer(replacedRetry, _connect);
      }
    } else {
      if (error != null) lastError = '$error';
      _scheduleRetry();
    }
    notifyListeners();
  }

  void _scheduleRetry() {
    if (_closed || _suspended) return;
    _retry?.cancel();
    final seconds = math.min(30, 1 << math.min(_failures, 5));
    _failures++;
    _retry = Timer(Duration(seconds: seconds), _connect);
  }

  /// Reconnects at once (e.g. after the app comes back to the foreground).
  void reconnectNow() {
    if (_closed || _suspended || _socket != null || _connecting) return;
    _retry?.cancel();
    unawaited(_connect());
  }

  /// Suspends the relay socket without permanently closing this link's streams.
  Future<void> suspend() async {
    if (_closed || _suspended) return;
    _suspended = true;
    _retry?.cancel();
    _retry = null;
    final ws = _socket;
    _socket = null;
    _channel?.reset();
    if (peerUp) _peer(false);
    notifyListeners();
    await ws?.close();
  }

  /// Resumes a suspended link and reconnects immediately.
  void resume() {
    if (_closed) return;
    if (!_suspended) {
      reconnectNow();
      return;
    }
    _suspended = false;
    _failures = 0;
    lastError = null;
    reconnectNow();
  }

  /// Sends a message to the peer; dropped while no encrypted session is up.
  void send(Map<String, Object?> message) => _channel?.send(message);

  void sendAudio(int kind, Float32List samples) {
    if (samples.isEmpty) return;
    _channel?.sendBinary(RemoteProtocol.encodeAudio(kind, samples));
  }

  Future<void> close() async {
    _closed = true;
    _suspended = false;
    _retry?.cancel();
    final ws = _socket;
    _socket = null;
    _channel?.reset();
    peerUp = false;
    await ws?.close();
    await _messages.close();
    await _audio.close();
  }
}
