import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'protocol.dart';
import 'remote_link.dart';

/// Pairing a phone with the desktop, in a room of its own.
///
/// The QR code the desktop shows carries a one-time key, fresh each time the pairing dialog
/// opens and dropped when it closes. The phone that scans it (and confirms it wants to pair, see
/// remote_app.dart) joins that room and asks to pair; both screens show the code of their
/// encrypted session ([RemoteLink.sessionFingerprint]), and the user allows the phone on the
/// desktop. Only then does the desktop send the phone its device key, over that session: the key
/// of the room the two use from then on. It never shows on a screen, so a photo of the QR code is
/// worth nothing once the dialog is closed, and a phone nobody allowed never gets in.
///
/// Messages, besides those of [RemoteProtocol]:
///   remote → host:  pair {platform}       the phone asks to pair
///   host → remote:  paired {key}          allowed: the device key (the phone keeps it)
///                   denied                the user refused it on the desktop
///   remote → host:  paired_ok             the phone saved the key (the room can close)
///
/// A device key that was once shown on a screen (pairings made before this) is replaced the
/// first time the phone connects with an app that knows how ([PhoneRekey]).
enum PairingState {
  /// Waiting for a phone in the pairing room.
  waiting,

  /// A phone joined and asked to pair: the user allows or refuses it ([PairingHost.request]).
  asking,

  /// Allowed: the phone has its device key.
  paired,
}

/// A phone asking to pair: what it says it is, and the code both screens show.
typedef PairingRequest = ({String platform, String code});

/// The desktop's side: the pairing room behind the QR code.
class PairingHost extends ChangeNotifier {
  PairingHost({required this.relay, required this.onPaired}) {
    _open();
  }

  final String relay;

  /// The user allowed a phone: [deviceKey] is the room it will use; the desktop moves its phone
  /// link there before the phone gets the key.
  final Future<void> Function(String deviceKey, String platform) onPaired;

  late RemoteLink _link;
  late String _key;
  StreamSubscription<Map<String, dynamic>>? _sub;

  PairingState state = PairingState.waiting;
  PairingRequest? request;

  /// The link the QR code shows: valid until this closes or a phone is refused.
  String get link => RemoteProtocol.pairingLink(relay, _key, once: true);

  /// Connected to the relay, so a phone can join.
  bool get online => _link.online;

  void _open() {
    _key = RemoteProtocol.newKey();
    _link = RemoteLink(relay: relay, key: _key, role: 'host');
    _link.addListener(notifyListeners);
    _sub = _link.messages.listen(_onMessage);
    _link.start();
  }

  Future<void> _reopen() async {
    await _sub?.cancel();
    _link.removeListener(notifyListeners);
    await _link.close();
    request = null;
    state = PairingState.waiting;
    _open();
    notifyListeners();
  }

  void _onMessage(Map<String, dynamic> m) {
    switch (m['t']) {
      case 'peer':
        if (m['up'] != true && state == PairingState.asking) {
          request = null;
          state = PairingState.waiting;
          notifyListeners();
        }
      case 'pair':
        final code = _link.sessionFingerprint;
        if (state == PairingState.paired || code == null) return;
        final platform = '${m['platform'] ?? ''}';
        request = (platform: platform.length > 40 ? platform.substring(0, 40) : platform, code: formatCode(code));
        state = PairingState.asking;
        debugPrint('pairing: a phone ($platform) asks to pair, code ${request!.code}');
        notifyListeners();
      case 'paired_ok':
        debugPrint('pairing: the phone saved its key');
    }
  }

  /// The user allowed the phone that is asking.
  Future<void> allow() async {
    final r = request;
    if (r == null || state != PairingState.asking) return;
    final deviceKey = RemoteProtocol.newKey();
    await onPaired(deviceKey, r.platform);
    _link.send({'t': 'paired', 'key': deviceKey});
    state = PairingState.paired;
    debugPrint('pairing: allowed');
    notifyListeners();
  }

  /// The user refused the phone that is asking: it is told, and the QR code changes (that key
  /// can't be tried again).
  Future<void> deny() async {
    if (state != PairingState.asking) return;
    _link.send({'t': 'denied'});
    debugPrint('pairing: refused');
    // Let the refusal reach the phone before the room closes.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await _reopen();
  }

  Future<void> close() async {
    await _sub?.cancel();
    _link.removeListener(notifyListeners);
    // Let a last message (paired) reach the phone.
    if (state == PairingState.paired) await Future<void>.delayed(const Duration(milliseconds: 500));
    await _link.close();
  }

  /// "a1b2c3d4" → "A1B2 C3D4", easier to compare across two screens.
  static String formatCode(String hex) {
    final h = hex.toUpperCase();
    return h.length <= 4 ? h : '${h.substring(0, 4)} ${h.substring(4)}';
  }
}

/// What a pairing ended with on the phone.
enum PairingOutcome { waiting, paired, denied }

/// The phone's side: joins the pairing room of a one-time link, asks to pair, and gets its device
/// key once the user allows it on the desktop.
class PairingClient extends ChangeNotifier {
  PairingClient({required this.relay, required String key, required this.onPaired})
      : _link = RemoteLink(relay: relay, key: key, role: 'remote') {
    _link.addListener(notifyListeners);
    _sub = _link.messages.listen(_onMessage);
    _link.start();
  }

  final String relay;
  final RemoteLink _link;
  late final StreamSubscription<Map<String, dynamic>> _sub;

  /// Saves the device key; the pairing is done once it returns.
  final Future<void> Function(String deviceKey) onPaired;

  PairingOutcome outcome = PairingOutcome.waiting;

  /// The code of the session with the desktop (shown on both screens), once it is up.
  String? get code {
    final c = _link.sessionFingerprint;
    return _link.peerUp && c != null ? PairingHost.formatCode(c) : null;
  }

  bool get online => _link.online;

  void _onMessage(Map<String, dynamic> m) {
    switch (m['t']) {
      case 'peer':
        if (m['up'] == true) _link.send({'t': 'pair', 'platform': Platform.operatingSystem});
        notifyListeners();
      case 'paired':
        final key = m['key'];
        if (outcome != PairingOutcome.waiting || key is! String || key.length < 32) return;
        unawaited(_paired(key));
      case 'denied':
        outcome = PairingOutcome.denied;
        notifyListeners();
    }
  }

  Future<void> _paired(String key) async {
    await onPaired(key);
    _link.send({'t': 'paired_ok'});
    outcome = PairingOutcome.paired;
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_sub.cancel());
    _link.removeListener(notifyListeners);
    unawaited(_link.close());
    super.dispose();
  }
}

/// Replacing a device key that was once shown on a screen (pairings made before one-time codes):
///   remote → host:  hello {..., rekey: true}   the phone's app can take a new key
///   host → remote:  rekey {key}                the new device key
///   remote → host:  rekey_ok                   saved: both move to the new room
abstract final class PhoneRekey {
  static const capability = 'rekey';
}
