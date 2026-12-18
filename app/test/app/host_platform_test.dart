import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/camera/camera_tools.dart';
import 'package:minerva/computer/computer.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/display/html_widgets.dart';
import 'package:minerva/display/video_widgets.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/workers/phone_call_worker.dart';

class _MissingComputer extends Computer {
  @override
  Future<List<Map<String, Object?>>> apps() => Future.error(MissingPluginException('minerva/computer'));
}

class _MissingCamera extends MacCamera {
  @override
  Future<({Uint8List jpeg, String camera})> capture() => Future.error(MissingPluginException('minerva/camera'));

  @override
  Future<PreparedPhoto> prepare(Uint8List data, {int maxSide = CameraTools.modelSide}) =>
      Future.error(MissingPluginException('minerva/camera'));
}

void main() {
  group('HostPlatform paths and homeDir', () {
    test('resolves home directory per OS', () {
      expect(HostPlatform.homeDir(os: HostOs.macos, env: {'HOME': '/Users/alex'}), '/Users/alex');
      expect(HostPlatform.homeDir(os: HostOs.linux, env: {'HOME': '/home/alex'}), '/home/alex');
      expect(HostPlatform.homeDir(os: HostOs.linux, env: const {}), '/');
      expect(
        HostPlatform.homeDir(os: HostOs.windows, env: {'USERPROFILE': r'C:\Users\alex'}),
        r'C:\Users\alex',
      );
      expect(
        HostPlatform.homeDir(
          os: HostOs.windows,
          env: {'HOMEDRIVE': 'D:', 'HOMEPATH': r'\Users\alex'},
        ),
        r'D:\Users\alex',
      );
      expect(HostPlatform.homeDir(os: HostOs.windows, env: const {}), r'C:\');
    });

    test('identifies absolute paths on POSIX and Windows', () {
      expect(HostPlatform.isAbsolutePath('/etc/hosts', os: HostOs.linux), isTrue);
      expect(HostPlatform.isAbsolutePath('relative/path', os: HostOs.linux), isFalse);
      expect(HostPlatform.isAbsolutePath(r'C:\Windows\System32', os: HostOs.windows), isTrue);
      expect(HostPlatform.isAbsolutePath('D:/Projects/minerva', os: HostOs.windows), isTrue);
      expect(HostPlatform.isAbsolutePath(r'\\server\share\file', os: HostOs.windows), isTrue);
      expect(HostPlatform.isAbsolutePath(r'relative\path', os: HostOs.windows), isFalse);
    });

    test('resolves tilde, relative and absolute paths per OS', () {
      expect(HostPlatform.resolvePath('~', home: '/home/alex', os: HostOs.linux), '/home/alex');
      expect(HostPlatform.resolvePath('~/docs/a.md', home: '/home/alex', os: HostOs.linux), '/home/alex/docs/a.md');
      expect(HostPlatform.resolvePath('docs/a.md', home: '/home/alex', os: HostOs.linux), '/home/alex/docs/a.md');
      expect(HostPlatform.resolvePath('/tmp/x', home: '/home/alex', os: HostOs.linux), '/tmp/x');

      expect(HostPlatform.resolvePath('~', home: r'C:\Users\alex', os: HostOs.windows), r'C:\Users\alex');
      expect(
        HostPlatform.resolvePath(r'~\docs\a.md', home: r'C:\Users\alex', os: HostOs.windows),
        r'C:\Users\alex\docs\a.md',
      );
      expect(
        HostPlatform.resolvePath('~/docs', home: r'C:\Users\alex', os: HostOs.windows),
        r'C:\Users\alex\docs',
      );
      expect(
        HostPlatform.resolvePath(r'D:\work\repo', home: r'C:\Users\alex', os: HostOs.windows),
        r'D:\work\repo',
      );
    });

    test('baseName handles POSIX and Windows separators', () {
      expect(HostPlatform.baseName('/a/b/c.txt'), 'c.txt');
      expect(HostPlatform.baseName('/a/b/dir/'), 'dir');
      expect(HostPlatform.baseName(r'C:\Users\alex\notes.md'), 'notes.md');
      expect(HostPlatform.baseName(r'C:\Users\alex\'), 'alex');
    });
  });

  group('HostPlatform shell and executable lookup', () {
    test('picks appropriate command shell on macOS, Linux and Windows', () {
      final mac = HostPlatform.commandShell('echo hi', os: HostOs.macos, env: const {});
      expect(mac.executable, '/bin/zsh');
      expect(mac.args, ['-lc', 'echo hi']);

      final linuxBash = HostPlatform.commandShell(
        'echo hi',
        os: HostOs.linux,
        env: const {},
        fileExists: (p) => p == '/bin/bash',
      );
      expect(linuxBash.executable, '/bin/bash');
      expect(linuxBash.args, ['-lc', 'echo hi']);

      final linuxSh = HostPlatform.commandShell(
        'echo hi',
        os: HostOs.linux,
        env: const {},
        fileExists: (_) => false,
      );
      expect(linuxSh.executable, '/bin/sh');

      final winDefault = HostPlatform.commandShell(
        'Write-Output hi',
        os: HostOs.windows,
        env: const {},
        fileExists: (_) => false,
      );
      expect(winDefault.executable, 'powershell.exe');
      expect(winDefault.args, ['-NoProfile', '-NonInteractive', '-Command', 'Write-Output hi']);

      final winPwsh = HostPlatform.commandShell(
        'Write-Output hi',
        os: HostOs.windows,
        env: {'PATH': r'C:\Program Files\PowerShell\7'},
        fileExists: (p) => p == r'C:\Program Files\PowerShell\7\pwsh.exe',
      );
      expect(winPwsh.executable, r'C:\Program Files\PowerShell\7\pwsh.exe');
    });

    test('finds executables with PATHEXT and OS-specific fallback dirs', () {
      final winClaude = HostPlatform.findExecutable(
        'claude',
        r'C:\Windows\System32',
        os: HostOs.windows,
        env: {'USERPROFILE': r'C:\Users\alex', 'APPDATA': r'C:\Users\alex\AppData\Roaming'},
        fileExists: (p) => p == r'C:\Users\alex\AppData\Roaming\npm\claude.cmd',
      );
      expect(winClaude, r'C:\Users\alex\AppData\Roaming\npm\claude.cmd');

      final linuxAgy = HostPlatform.findExecutable(
        'agy',
        '/usr/bin',
        os: HostOs.linux,
        env: {'HOME': '/home/alex'},
        fileExists: (p) => p == '/home/alex/.local/bin/agy',
      );
      expect(linuxAgy, '/home/alex/.local/bin/agy');
    });

    test('defaultLogPath and webhookHelperName match OS conventions', () {
      expect(
        HostPlatform.defaultLogPath(os: HostOs.macos, env: {'HOME': '/Users/alex'}),
        '/Users/alex/Library/Logs/Minerva.log',
      );
      expect(
        HostPlatform.defaultLogPath(os: HostOs.linux, env: {'HOME': '/home/alex'}),
        '/home/alex/.local/state/minerva/Minerva.log',
      );
      expect(
        HostPlatform.defaultLogPath(
          os: HostOs.linux,
          env: {'HOME': '/home/alex', 'XDG_STATE_HOME': '/var/state'},
        ),
        '/var/state/minerva/Minerva.log',
      );
      expect(
        HostPlatform.defaultLogPath(
          os: HostOs.windows,
          env: {'USERPROFILE': r'C:\Users\alex', 'LOCALAPPDATA': r'C:\Users\alex\AppData\Local'},
        ),
        r'C:\Users\alex\AppData\Local\Minerva\Logs\Minerva.log',
      );
      expect(HostPlatform.webhookHelperName(HostOs.macos), 'minerva-webhooks');
      expect(HostPlatform.webhookHelperName(HostOs.linux), 'minerva-webhooks');
      expect(HostPlatform.webhookHelperName(HostOs.windows), 'minerva-webhooks.exe');
    });

    test('sha256Of computes accurate digest', () async {
      final dir = await Directory.systemTemp.createTemp('minerva-sha-');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/hello.txt');
      await f.writeAsString('hello');
      // echo -n hello | shasum -a 256
      expect(
        await HostPlatform.sha256Of(f.path),
        '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824',
      );
    });
  });

  group('Cross-platform tool and display fallbacks', () {
    test('Vault.commandWithEnv supports PowerShell syntax', () async {
      final dir = await Directory.systemTemp.createTemp('minerva-vault-pwsh-');
      addTearDown(() => dir.delete(recursive: true));
      final vault = await Vault.open(dir.path, keys: MemorySecrets());
      await vault.save('gh', 'GitHub', const [VaultField('token', 'ghp_secret123456')]);
      const ph = '{{' 'vault:gh.token}}';

      final (pwshUnquoted, env1) = vault.commandWithEnv(
        'gh auth login --with-token $ph',
        powershell: true,
      );
      expect(pwshUnquoted, r'gh auth login --with-token "$($env:MINERVA_VAULT_1)"');
      expect(env1['MINERVA_VAULT_1'], 'ghp_secret123456');

      final (pwshDouble, _) = vault.commandWithEnv(
        'curl -H "Authorization: Bearer $ph" https://api.example.com',
        powershell: true,
      );
      expect(pwshDouble, r'curl -H "Authorization: Bearer $($env:MINERVA_VAULT_1)" https://api.example.com');
    });

    test('isPlayableVideoUrl accepts Windows drive paths', () {
      expect(isPlayableVideoUrl(r'C:\Users\alex\clip.mp4'), isTrue);
      expect(isPlayableVideoUrl('D:/Videos/demo.mov'), isTrue);
      expect(isPlayableVideoUrl('/tmp/clip.mp4'), isTrue);
      expect(isPlayableVideoUrl('https://example.com/a.mp4'), isTrue);
      expect(isPlayableVideoUrl('relative.mp4'), isFalse);
    });

    test('ComputerTools returns clear error when native channel is absent', () async {
      final tools = ComputerTools(computer: _MissingComputer());
      final r = await tools.call('apps', const {});
      expect(r.isError, isTrue);
      expect(r.text, contains('not available on this platform'));
    });

    test('CameraTools degrades gracefully when native channel is absent', () async {
      final dir = await Directory.systemTemp.createTemp('minerva-cam-fallback-');
      addTearDown(() => dir.delete(recursive: true));
      final fakeJpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xD9]);
      final tools = CameraTools(
        onPhone: () => true,
        phone: (_) async => {'jpeg': base64Encode(fakeJpeg)},
        mac: _MissingCamera(),
        dir: dir.path,
      );

      final desk = await tools.call('camera', const {'device': 'mac'});
      expect(desk.isError, isTrue);
      expect(desk.text, contains('not available on this platform'));

      final phone = await tools.call('camera', const {'device': 'phone'});
      expect(phone.isError, isFalse);
      expect(phone.jpeg, fakeJpeg);
      expect(phone.text, contains('saved to'));
    });

    testWidgets('DisplayHtml renders clean fallback when WebViewPlatform is unavailable', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DisplayHtml(
              componentId: 'p1',
              html: '<p>Hello</p>',
              onMessage: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('Embedded WebView views are not available'), findsOneWidget);
    });

    test('PhoneCallWorker supports Linux ttyACM and Windows USERPROFILE defaults', () {
      expect(PhoneCallWorker.serialPortPrefixes, contains('ttyACM'));
      expect(
        PhoneCallWorker.defaultExecutable(environment: {'USERPROFILE': r'C:\Users\alex'}),
        r'C:\Users\alex/.local/bin/minerva-call',
      );
    });
  });
}
