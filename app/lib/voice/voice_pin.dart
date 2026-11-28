import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:cryptography/cryptography.dart';

/// The PIN that confirms an order is the owner's where there is no fingerprint to ask for (a Mac
/// without Touch ID or with its lid closed, a phone without biometrics).
///
/// Only a salted PBKDF2-HMAC-SHA256 hash of it is kept, in `<dataDir>/voice_pin.json` (mode
/// 0600, never in the repo nor sent anywhere). After [maxFailures] wrong PINs in a row it refuses
/// every PIN for [lockout].
class VoicePin {
  VoicePin(this.path, {this.iterations = defaultIterations});

  final String path;

  /// PBKDF2 rounds for a new hash (a saved one keeps its own).
  final int iterations;

  /// Pure Dart PBKDF2 takes about 0.4 s for these: more would make every PIN typed wait. A short
  /// PIN is guessable from its hash whatever the rounds; what keeps it safe is the file being the
  /// user's alone (0600) and the [lockout] when it is tried by hand.
  static const defaultIterations = 20000;

  static const minLength = 4;
  static const maxLength = 12;
  static const maxFailures = 5;
  static const lockout = Duration(minutes: 5);

  static final _digits = RegExp(r'^\d+$');

  Map<String, dynamic>? _saved;
  int _failures = 0;
  DateTime? _lockedUntil;

  /// A PIN is set.
  bool get isSet => _saved != null;

  /// [pin] can be a PIN: [minLength] to [maxLength] digits.
  static bool valid(String pin) => pin.length >= minLength && pin.length <= maxLength && _digits.hasMatch(pin);

  /// Reads the saved hash (none or unreadable: no PIN).
  Future<void> load() async {
    try {
      final f = File(path);
      if (!await f.exists()) return;
      final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      if (m['kdf'] != 'pbkdf2-hmac-sha256' || m['salt'] is! String || m['hash'] is! String || m['iterations'] is! int) {
        return;
      }
      _saved = m;
    } catch (_) {
      _saved = null;
    }
  }

  /// Sets the PIN (a new salt every time).
  Future<void> set(String pin) async {
    if (!valid(pin)) throw ArgumentError('the PIN must be $minLength to $maxLength digits');
    final r = math.Random.secure();
    final salt = List<int>.generate(16, (_) => r.nextInt(256));
    final hash = await _derive(pin, salt, iterations);
    final m = {
      'kdf': 'pbkdf2-hmac-sha256',
      'iterations': iterations,
      'salt': base64Encode(salt),
      'hash': base64Encode(hash),
    };
    // Owner-only before anything is written to it.
    final tmp = File('$path.tmp');
    await tmp.writeAsString('');
    await Process.run('/bin/chmod', ['600', tmp.path]);
    await tmp.writeAsString(jsonEncode(m), flush: true);
    await tmp.rename(path);
    _saved = m;
    _failures = 0;
    _lockedUntil = null;
  }

  /// Removes the PIN.
  Future<void> clear() async {
    _saved = null;
    final f = File(path);
    if (await f.exists()) await f.delete();
  }

  /// Wrong PINs are refused until then.
  bool locked(DateTime now) {
    final l = _lockedUntil;
    return l != null && now.isBefore(l);
  }

  /// Whether [pin] is the PIN (always false while [locked] or with no PIN set).
  Future<bool> verify(String pin, {DateTime? now}) async {
    final m = _saved;
    final t = now ?? DateTime.now();
    if (m == null || locked(t)) return false;
    final hash = await _derive(pin, base64Decode(m['salt'] as String), m['iterations'] as int);
    final want = base64Decode(m['hash'] as String);
    var diff = hash.length ^ want.length;
    for (var i = 0; i < math.min(hash.length, want.length); i++) {
      diff |= hash[i] ^ want[i];
    }
    if (diff == 0) {
      _failures = 0;
      return true;
    }
    if (++_failures >= maxFailures) {
      _failures = 0;
      _lockedUntil = t.add(lockout);
    }
    return false;
  }

  /// In another isolate: the rounds take a while in Dart, and the UI must not stall.
  static Future<List<int>> _derive(String pin, List<int> salt, int iterations) =>
      Isolate.run(() => _deriveHere(pin, salt, iterations));

  static Future<List<int>> _deriveHere(String pin, List<int> salt, int iterations) async {
    final kdf = Pbkdf2(macAlgorithm: Hmac.sha256(), iterations: iterations, bits: 256);
    final key = await kdf.deriveKeyFromPassword(password: pin, nonce: salt);
    return key.extractBytes();
  }
}
