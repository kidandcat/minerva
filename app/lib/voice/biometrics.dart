import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// How a fingerprint check ended ([Biometrics.authenticate]).
enum AuthResult {
  /// The owner's fingerprint (or face).
  ok,

  /// Cancelled, or given up on ([Biometrics.cancel]).
  cancel,

  /// The user chose the PIN instead.
  fallback,

  /// No fingerprint can be asked for here: no sensor, none enrolled, the Mac's lid closed, locked
  /// out after too many tries, or the app is not in front (the phone).
  unavailable,

  /// The fingerprints did not match.
  failed,
}

/// The device's own fingerprint check: Touch ID on the Mac (LocalAuthentication), the phone's
/// biometrics on Android (BiometricPrompt). Channel `minerva/auth`, the same contract on both:
///   available() -> bool
///   authenticate({title, reason, fallback?, cancel}) -> ok | cancel | fallback | unavailable | failed
///     (fallback: the label of a button that chooses the PIN; none without one)
///   cancel()     ends the check in progress (it answers cancel)
class Biometrics {
  static const _channel = MethodChannel('minerva/auth');

  /// Whether a fingerprint can be asked for now.
  static Future<bool> available() async {
    try {
      return await _channel.invokeMethod<bool>('available') ?? false;
    } catch (e) {
      debugPrint('biometrics: $e');
      return false;
    }
  }

  static Future<AuthResult> authenticate({
    required String title,
    required String reason,
    String? fallback,
    required String cancel,
  }) async {
    try {
      final r = await _channel.invokeMethod<String>(
          'authenticate', {'title': title, 'reason': reason, 'fallback': fallback, 'cancel': cancel});
      return AuthResult.values.where((v) => v.name == r).firstOrNull ?? AuthResult.unavailable;
    } catch (e) {
      debugPrint('biometrics: $e');
      return AuthResult.unavailable;
    }
  }

  static Future<void> cancel() async {
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }
}
