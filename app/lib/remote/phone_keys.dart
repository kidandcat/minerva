import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../store/secrets.dart';
import '../store/store.dart';
import 'protocol.dart';

/// The desktop's device key for its paired phone (the room they use, see pairing.dart), kept in
/// the [SecretStore] (the login Keychain on the Mac), and what is known of that phone.
///
/// Store keys: `remote_device` {platform, since} of the phone allowed last; `remote_key_shown`
/// when the key was once shown in a QR code (pairings from before one-time codes), so it is
/// replaced the next time the phone connects ([startRekey]). Older builds kept the key itself in
/// the store as `remote_key`: [load] moves it.
class PhoneKeys {
  PhoneKeys(this.store, this.secrets);

  final Store store;
  final SecretStore secrets;

  static const _secretName = 'remote_key';

  /// The device key, or null while no phone is paired.
  String? key;

  /// The key being given to the phone in place of a shown one, until it says it saved it.
  String? _next;

  /// The key was shown on a screen once: replace it when the phone can take a new one.
  bool get shown => store.get('remote_key_shown') == '1';

  /// The phone allowed last: its platform and since when.
  ({String platform, DateTime since})? get device {
    try {
      final m = jsonDecode(store.get('remote_device') ?? '') as Map<String, dynamic>;
      return (
        platform: '${m['platform'] ?? ''}',
        since: DateTime.fromMillisecondsSinceEpoch((m['since'] as num).toInt()),
      );
    } catch (_) {
      return null;
    }
  }

  /// Reads the key, moving one left in the store by an older build (written, read back, and only
  /// then removed from the store). A store that cannot be read leaves the phone unpaired for this
  /// run, and the key where it is.
  Future<void> load() async {
    try {
      key = await secrets.read(_secretName);
      final legacy = store.get(_secretName);
      if (legacy == null) return;
      if (key == null) {
        await secrets.write(_secretName, legacy);
        if (await secrets.read(_secretName) != legacy) {
          throw SecretStoreException('the key did not read back from the ${secrets.kind}');
        }
        key = legacy;
        // It was in every QR code shown so far.
        store.set('remote_key_shown', '1');
        debugPrint('phone: pairing key moved into the ${secrets.kind}');
      }
      store.set(_secretName, null);
    } catch (e) {
      debugPrint('phone: the pairing key could not be read: $e');
    }
  }

  /// The user allowed a phone ([platform]) in the pairing room: [newKey] is its device key.
  Future<void> paired(String newKey, String platform) async {
    await secrets.write(_secretName, newKey);
    key = newKey;
    _next = null;
    store.set('remote_key_shown', null);
    store.set('remote_device', jsonEncode({'platform': platform, 'since': DateTime.now().millisecondsSinceEpoch}));
  }

  /// Forgets the phone: its key no longer opens anything.
  Future<void> forget() async {
    await secrets.delete(_secretName);
    key = null;
    _next = null;
    store.set('remote_key_shown', null);
    store.set('remote_device', null);
  }

  /// A new key for a phone whose key was [shown], or null when there is nothing to replace (or
  /// a replacement is already on its way).
  String? startRekey() {
    if (key == null || !shown || _next != null) return null;
    return _next = RemoteProtocol.newKey();
  }

  /// The phone saved the key from [startRekey]: it becomes the device key (returned).
  Future<String?> finishRekey() async {
    final k = _next;
    if (k == null) return null;
    await secrets.write(_secretName, k);
    key = k;
    _next = null;
    store.set('remote_key_shown', null);
    debugPrint('phone: replaced the pairing key that was shown in a QR code');
    return k;
  }

  /// The phone left before saving the new key: try again next time.
  void cancelRekey() => _next = null;
}
