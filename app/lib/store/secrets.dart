import 'dart:io';

import 'package:flutter/services.dart';

import '../app/host_platform.dart';

/// Where Minerva keeps its own secrets: the vault's key and the phone's pairing key.
///
/// On desktop they live in the OS secret store ([KeychainSecrets]) when available: the login
/// Keychain on macOS (`macos/Runner/Keychain.swift`), Credential Manager sealed with DPAPI on
/// Windows (`windows/runner/keychain.cpp`), and Secret Service via `libsecret` on Linux
/// (`linux/runner/keychain.cc`). Another program reading the data dir then gets the sealed vault
/// without its key. Elsewhere (tests, tools, or headless hosts without a secret-store service)
/// they are files of mode 0600 ([FileSecrets]).
abstract class SecretStore {
  /// The value of [name], or null when there is none. Throws [SecretStoreException] when the
  /// store cannot be read (so the caller never mistakes a locked store for an empty one).
  Future<String?> read(String name);

  Future<void> write(String name, String value);

  Future<void> delete(String name);

  /// What the store is, for the log.
  String get kind;

  /// The OS secret store (`minerva/keychain`) on desktop when its channel answers, else files
  /// in [fallbackDir].
  static Future<SecretStore> platform(String fallbackDir, {HostOs? os}) async {
    if (HostPlatform.isDesktop(os)) {
      final k = KeychainSecrets(os: os);
      try {
        await k.read('probe');
        return k;
      } on MissingPluginException {
        // No native side (flutter test, a tool run with dart, or runner not wired yet).
      } on SecretStoreException catch (e) {
        // The OS store answered with an error (e.g. locked keyring / cancelled prompt): keep
        // using it unless the platform explicitly reports no secret-store service is available.
        if (!e.unavailable) return k;
      }
    }
    return FileSecrets(fallbackDir);
  }
}

class SecretStoreException implements Exception {
  const SecretStoreException(this.message, {this.unavailable = false});

  final String message;

  /// True when the host has no secret-store service available (e.g. headless Linux without
  /// `org.freedesktop.secrets`), allowing [SecretStore.platform] to fall back to [FileSecrets].
  final bool unavailable;

  @override
  String toString() => message;
}

/// The OS secret store, through the `minerva/keychain` channel:
/// - macOS: login Keychain (`macos/Runner/Keychain.swift`)
/// - Windows: Credential Manager + DPAPI (`windows/runner/keychain.cpp`)
/// - Linux: Secret Service / `libsecret` (`linux/runner/keychain.cc`)
class KeychainSecrets implements SecretStore {
  const KeychainSecrets({this._os, this._channel = defaultChannel});

  static const channelName = 'minerva/keychain';
  static const defaultChannel = MethodChannel(channelName);

  final HostOs? _os;
  final MethodChannel _channel;

  static String kindFor(HostOs os) => switch (os) {
        HostOs.macos => 'Keychain',
        HostOs.windows => 'Windows Credential Manager',
        HostOs.linux => 'Secret Service',
        _ => 'Keychain',
      };

  @override
  String get kind => kindFor(_os ?? HostPlatform.currentOs);

  Future<T?> _call<T>(String method, Map<String, Object?> args) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw SecretStoreException(
        '$kind ${e.message ?? e.code}',
        unavailable: e.code == 'unavailable',
      );
    }
  }

  @override
  Future<String?> read(String name) => _call<String>('read', {'name': name});

  @override
  Future<void> write(String name, String value) => _call<void>('write', {'name': name, 'value': value});

  @override
  Future<void> delete(String name) => _call<void>('delete', {'name': name});
}

/// One file per secret in a directory of mode 0700, each of mode 0600.
class FileSecrets implements SecretStore {
  FileSecrets(this.dir);

  final String dir;

  @override
  String get kind => 'files in $dir';

  static final _name = RegExp(r'^[a-z0-9_-]{1,64}$');

  File _file(String name) {
    if (!_name.hasMatch(name)) throw SecretStoreException('invalid secret name "$name"');
    return File('$dir/$name');
  }

  @override
  Future<String?> read(String name) async {
    final f = _file(name);
    try {
      return await f.exists() ? await f.readAsString() : null;
    } on FileSystemException catch (e) {
      throw SecretStoreException('could not read $name: ${e.message}');
    }
  }

  @override
  Future<void> write(String name, String value) async {
    final d = Directory(dir);
    if (!d.existsSync()) await d.create(recursive: true);
    await _chmod('700', dir);
    final f = _file(name);
    final tmp = File('${f.path}.tmp-${DateTime.now().microsecondsSinceEpoch}');
    // Created empty and restricted before the secret goes in.
    await tmp.writeAsString('', flush: true);
    await _chmod('600', tmp.path);
    await tmp.writeAsString(value, flush: true);
    await tmp.rename(f.path);
  }

  @override
  Future<void> delete(String name) async {
    final f = _file(name);
    if (await f.exists()) await f.delete();
  }

  static Future<void> _chmod(String mode, String path) => HostPlatform.chmodStrict(
        mode,
        path,
        onError: (err) => SecretStoreException('chmod $mode failed: $err'),
      );
}

/// A store in memory, for tests.
class MemorySecrets implements SecretStore {
  final values = <String, String>{};

  /// Set to make every call fail, as a locked Keychain would.
  bool locked = false;

  @override
  String get kind => 'memory';

  void _check() {
    if (locked) throw const SecretStoreException('locked');
  }

  @override
  Future<String?> read(String name) async {
    _check();
    return values[name];
  }

  @override
  Future<void> write(String name, String value) async {
    _check();
    values[name] = value;
  }

  @override
  Future<void> delete(String name) async {
    _check();
    values.remove(name);
  }
}
