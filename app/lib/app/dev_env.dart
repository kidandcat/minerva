import 'dart:io';

/// The MINERVA_* environment overrides that move Minerva's data, models or webhook helper
/// somewhere else. They are for development and tests, so a release build ignores them: a line
/// added to ~/.zprofile or the LaunchAgent plist must not swap the helper binary Minerva runs or
/// the folder it trusts.
abstract final class DevEnv {
  static const _release = bool.fromEnvironment('dart.vm.product');

  /// [name] from the environment in debug builds (empty counts as unset); null in release.
  static String? get(String name) => _release ? null : nonEmpty(Platform.environment[name]);

  /// The relay override (MINERVA_RELAY). The relay never sees the phone link's plaintext, so a
  /// release build still takes a `wss://` one (for a self-hosted relay); plain `ws://` only in
  /// debug, as for pairing links.
  static String? relay() {
    final v = nonEmpty(Platform.environment['MINERVA_RELAY']);
    if (v == null) return null;
    final uri = Uri.tryParse(v);
    if (uri == null || uri.host.isEmpty) return null;
    return uri.scheme == 'wss' || (uri.scheme == 'ws' && !_release) ? v : null;
  }

  static String? nonEmpty(String? v) => v == null || v.isEmpty ? null : v;
}
