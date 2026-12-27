import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/remote/phone_keys.dart';
import 'package:minerva/remote/protocol.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/vault/vault.dart';

import '../support/file_mode.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, null);
  });

  group('KeychainSecrets', () {
    test('kindFor returns OS-specific names while keeping macOS verbatim', () {
      expect(KeychainSecrets.kindFor(HostOs.macos), 'Keychain');
      expect(KeychainSecrets.kindFor(HostOs.windows), 'Windows Credential Manager');
      expect(KeychainSecrets.kindFor(HostOs.linux), 'Secret Service');
      expect(KeychainSecrets.kindFor(HostOs.android), 'Keychain');
      expect(KeychainSecrets.kindFor(HostOs.ios), 'Keychain');
      expect(KeychainSecrets.kindFor(HostOs.other), 'Keychain');
    });

    test('read, write, overwrite, and delete follow the minerva/keychain contract', () async {
      final calls = <(String, Map<String, Object?>)>[];
      final backing = <String, String>{};
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (call) async {
        final args = Map<String, Object?>.from(call.arguments as Map);
        calls.add((call.method, args));
        final name = args['name'] as String;
        switch (call.method) {
          case 'read':
            return backing[name];
          case 'write':
            backing[name] = args['value'] as String;
            return null;
          case 'delete':
            backing.remove(name);
            return null;
          default:
            throw MissingPluginException('unknown ${call.method}');
        }
      });

      const store = KeychainSecrets(os: HostOs.linux);
      expect(store.kind, 'Secret Service');

      // Missing read and idempotent delete.
      expect(await store.read('vault_key'), isNull);
      await store.delete('vault_key');

      // Create, read, overwrite, empty value, and Unicode round-trip.
      await store.write('vault_key', 'abc-123');
      expect(await store.read('vault_key'), 'abc-123');

      await store.write('vault_key', 'updated-ñ-日本語-🔑');
      expect(await store.read('vault_key'), 'updated-ñ-日本語-🔑');

      await store.write('empty', '');
      expect(await store.read('empty'), '');

      await store.delete('vault_key');
      expect(await store.read('vault_key'), isNull);

      final expected = const <(String, Map<String, Object?>)>[
        ('read', {'name': 'vault_key'}),
        ('delete', {'name': 'vault_key'}),
        ('write', {'name': 'vault_key', 'value': 'abc-123'}),
        ('read', {'name': 'vault_key'}),
        ('write', {'name': 'vault_key', 'value': 'updated-ñ-日本語-🔑'}),
        ('read', {'name': 'vault_key'}),
        ('write', {'name': 'empty', 'value': ''}),
        ('read', {'name': 'empty'}),
        ('delete', {'name': 'vault_key'}),
        ('read', {'name': 'vault_key'}),
      ];
      expect(calls.length, expected.length);
      for (var i = 0; i < expected.length; i++) {
        expect(calls[i].$1, expected[i].$1);
        expect(calls[i].$2, expected[i].$2);
      }
    });

    test('maps PlatformException codes to SecretStoreException with unavailable flag', () async {
      PlatformException nextError = PlatformException(code: 'keychain', message: 'locked');
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (_) async {
        throw nextError;
      });

      const mac = KeychainSecrets(os: HostOs.macos);
      await expectLater(
        mac.read('k'),
        throwsA(isA<SecretStoreException>()
            .having((e) => e.message, 'message', 'Keychain locked')
            .having((e) => e.unavailable, 'unavailable', isFalse)),
      );

      nextError = PlatformException(code: 'args', message: 'name missing');
      const win = KeychainSecrets(os: HostOs.windows);
      await expectLater(
        win.write('', 'v'),
        throwsA(isA<SecretStoreException>()
            .having((e) => e.message, 'message', 'Windows Credential Manager name missing')
            .having((e) => e.unavailable, 'unavailable', isFalse)),
      );

      nextError = PlatformException(code: 'unavailable', message: 'no dbus');
      const linux = KeychainSecrets(os: HostOs.linux);
      await expectLater(
        linux.read('k'),
        throwsA(isA<SecretStoreException>()
            .having((e) => e.message, 'message', 'Secret Service no dbus')
            .having((e) => e.unavailable, 'unavailable', isTrue)),
      );

      nextError = PlatformException(code: 'keychain');
      await expectLater(
        mac.delete('k'),
        throwsA(isA<SecretStoreException>()
            .having((e) => e.message, 'message', 'Keychain keychain')
            .having((e) => e.unavailable, 'unavailable', isFalse)),
      );
    });
  });

  group('SecretStore.platform', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-secret-platform-');
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    test('selects KeychainSecrets with OS-specific kind on all desktop OSes', () async {
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (call) async {
        expect(call.method, 'read');
        expect(call.arguments, {'name': 'probe'});
        return null;
      });

      for (final (os, expectedKind) in const [
        (HostOs.macos, 'Keychain'),
        (HostOs.windows, 'Windows Credential Manager'),
        (HostOs.linux, 'Secret Service'),
      ]) {
        final store = await SecretStore.platform(tmp.path, os: os);
        expect(store, isA<KeychainSecrets>(), reason: '$os');
        expect(store.kind, expectedKind, reason: '$os');
      }
    });

    test('falls back to FileSecrets on MissingPluginException', () async {
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, null);
      for (final os in const [HostOs.macos, HostOs.windows, HostOs.linux]) {
        final store = await SecretStore.platform(tmp.path, os: os);
        expect(store, isA<FileSecrets>(), reason: '$os');
      }
    });

    test('keeps KeychainSecrets when probe fails with locked/keychain error', () async {
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (_) async {
        throw PlatformException(code: 'keychain', message: 'keyring is locked');
      });

      for (final os in const [HostOs.macos, HostOs.windows, HostOs.linux]) {
        final store = await SecretStore.platform(tmp.path, os: os);
        expect(store, isA<KeychainSecrets>(), reason: '$os');
      }
    });

    test('falls back to FileSecrets when probe reports unavailable', () async {
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (_) async {
        throw PlatformException(code: 'unavailable', message: 'org.freedesktop.secrets missing');
      });

      for (final os in const [HostOs.linux, HostOs.windows]) {
        final store = await SecretStore.platform(tmp.path, os: os);
        expect(store, isA<FileSecrets>(), reason: '$os');
      }
    });

    test('returns FileSecrets without probing on non-desktop OSes', () async {
      var probed = false;
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (_) async {
        probed = true;
        return null;
      });

      for (final os in const [HostOs.android, HostOs.ios]) {
        final store = await SecretStore.platform(tmp.path, os: os);
        expect(store, isA<FileSecrets>(), reason: '$os');
      }
      expect(probed, isFalse);
    });
  });

  group('FileSecrets', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-file-secrets-');
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    test('writes atomically with private modes and deletes cleanly', () async {
      final dir = '${tmp.path}/secrets';
      final secrets = FileSecrets(dir);

      expect(await secrets.read('vault_key'), isNull);
      await secrets.delete('vault_key');

      await secrets.write('vault_key', 'first');
      expect(await secrets.read('vault_key'), 'first');
      expectPosixMode(dir, '700');
      expectPosixMode('$dir/vault_key', '600');

      await secrets.write('vault_key', 'second');
      expect(await secrets.read('vault_key'), 'second');
      expect(
        Directory(dir).listSync().map((e) => HostPlatform.baseName(e.path)).toSet(),
        {'vault_key'},
      );

      await secrets.delete('vault_key');
      expect(await secrets.read('vault_key'), isNull);
    });

    test('rejects invalid secret names', () async {
      final secrets = FileSecrets('${tmp.path}/secrets');
      for (final bad in const ['', '../escape', 'UPPER', 'a/b', 'has space']) {
        await expectLater(secrets.read(bad), throwsA(isA<SecretStoreException>()), reason: bad);
        await expectLater(secrets.write(bad, 'v'), throwsA(isA<SecretStoreException>()), reason: bad);
        await expectLater(secrets.delete(bad), throwsA(isA<SecretStoreException>()), reason: bad);
      }
    });
  });

  group('MemorySecrets', () {
    test('round-trips and respects locked flag', () async {
      final secrets = MemorySecrets();
      expect(await secrets.read('k'), isNull);
      await secrets.write('k', 'v');
      expect(await secrets.read('k'), 'v');
      secrets.locked = true;
      await expectLater(
        secrets.read('k'),
        throwsA(isA<SecretStoreException>().having((e) => e.unavailable, 'unavailable', isFalse)),
      );
      await expectLater(secrets.write('k', 'v2'), throwsA(isA<SecretStoreException>()));
      await expectLater(secrets.delete('k'), throwsA(isA<SecretStoreException>()));
      secrets.locked = false;
      await secrets.delete('k');
      expect(await secrets.read('k'), isNull);
    });
  });

  group('Vault and PhoneKeys over KeychainSecrets', () {
    late Directory tmp;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-keychain-integration-');
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    test('Vault migrates legacy key file into mocked minerva/keychain and respects locked store', () async {
      final vaultDir = '${tmp.path}/vault';
      final backing = <String, String>{};
      var locked = false;
      messenger.setMockMethodCallHandler(KeychainSecrets.defaultChannel, (call) async {
        if (locked) throw PlatformException(code: 'keychain', message: 'locked');
        final args = (call.arguments as Map).cast<String, Object?>();
        final name = args['name'] as String;
        switch (call.method) {
          case 'read':
            return backing[name];
          case 'write':
            backing[name] = args['value'] as String;
            return null;
          case 'delete':
            backing.remove(name);
            return null;
        }
        return null;
      });

      // Legacy file-backed vault.
      final legacy = await Vault.open(vaultDir);
      await legacy.save('svc', 'desc', const [VaultField('token', 'tok-value-12345')]);
      expect(File('$vaultDir/key').existsSync(), isTrue);
      final vaultBinBefore = File('$vaultDir/vault.bin').readAsBytesSync();

      // Locked OS store must not touch key file or vault.bin.
      locked = true;
      const kc = KeychainSecrets(os: HostOs.linux);
      final blocked = await Vault.open(vaultDir, keys: kc);
      expect(blocked.loadError, isNotNull);
      expect(File('$vaultDir/key').existsSync(), isTrue);
      expect(File('$vaultDir/vault.bin').readAsBytesSync(), vaultBinBefore);

      // Unlocked OS store migrates and shreds legacy key file.
      locked = false;
      final migrated = await Vault.open(vaultDir, keys: kc);
      expect(migrated.loadError, isNull);
      expect(migrated.value('svc', 'token'), 'tok-value-12345');
      expect(File('$vaultDir/key').existsSync(), isFalse);
      expect(base64Decode(backing[Vault.keyName]!).length, 32);

      // PhoneKeys round-trip over the same channel.
      final store = Store.memory(tmp.path);
      final phoneKeys = PhoneKeys(store, kc);
      final deviceKey = RemoteProtocol.newKey();
      await phoneKeys.paired(deviceKey, 'android');
      expect(backing['remote_key'], deviceKey);
      final reloaded = PhoneKeys(store, kc);
      await reloaded.load();
      expect(reloaded.key, deviceKey);
      await reloaded.forget();
      expect(backing.containsKey('remote_key'), isFalse);
    });
  });
}
