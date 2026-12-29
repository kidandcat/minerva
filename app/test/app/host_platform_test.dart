import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/brain/system_prompt.dart';
import 'package:minerva/camera/camera_tools.dart';
import 'package:minerva/computer/computer.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/display/html_widgets.dart';
import 'package:minerva/display/video_widgets.dart';
import 'package:minerva/routines/routines.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/tools/command_tools.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/workers/phone_call_worker.dart';
import 'package:minerva/workers/workers.dart';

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

    test('reads PATH case-insensitively and detects separators and shell shims', () {
      expect(HostPlatform.pathValue({'PATH': '/usr/bin', 'Path': 'ignored'}), '/usr/bin');
      expect(HostPlatform.pathValue({'Path': r'C:\Windows\System32'}), r'C:\Windows\System32');
      expect(HostPlatform.pathValue({'pAtH': '/opt/bin'}), '/opt/bin');
      expect(HostPlatform.pathValue(const {}), isEmpty);

      expect(HostPlatform.hasPathSeparator('/usr/bin/node'), isTrue);
      expect(HostPlatform.hasPathSeparator(r'C:\tools\app.exe'), isTrue);
      expect(HostPlatform.hasPathSeparator('node'), isFalse);

      expect(HostPlatform.needsShell(r'C:\npm\claude.cmd', os: HostOs.windows), isTrue);
      expect(HostPlatform.needsShell(r'C:\tools\agy.BAT', os: HostOs.windows), isTrue);
      expect(HostPlatform.needsShell(r'C:\tools\codex.exe', os: HostOs.windows), isFalse);
      expect(HostPlatform.needsShell('/tmp/tool.cmd', os: HostOs.linux), isFalse);
      expect(HostPlatform.needsShell('/tmp/tool.cmd', os: HostOs.macos), isFalse);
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

  group('OS-aware prompt descriptors and tool copy', () {
    test('returns expected labels and command hints per OS', () {
      expect(HostPlatform.deviceLabel(HostOs.macos), 'Mac');
      expect(HostPlatform.deviceLabel(HostOs.linux), 'Linux PC');
      expect(HostPlatform.deviceLabel(HostOs.windows), 'Windows PC');
      expect(HostPlatform.shellLabel(HostOs.macos), 'zsh');
      expect(HostPlatform.shellLabel(HostOs.linux), 'bash');
      expect(HostPlatform.shellLabel(HostOs.windows), 'PowerShell');
      expect(HostPlatform.openCommandHint(HostOs.macos), 'open URL, open -a App');
      expect(HostPlatform.openCommandHint(HostOs.linux), 'xdg-open URL, gtk-launch App');
      expect(HostPlatform.openCommandHint(HostOs.windows), 'Start-Process URL, Start-Process App');
      expect(HostPlatform.muteVolumeHint(HostOs.macos), "osascript -e 'set volume output volume 0'");
      expect(HostPlatform.muteVolumeHint(HostOs.linux), 'pactl set-sink-mute @DEFAULT_SINK@ 1');
      expect(HostPlatform.muteVolumeHint(HostOs.windows), contains('WScript.Shell'));
      expect(HostPlatform.computerShellHint(HostOs.macos), 'open -a, osascript');
      expect(HostPlatform.computerShellHint(HostOs.linux), 'xdg-open, pactl');
      expect(HostPlatform.computerShellHint(HostOs.windows), 'Start-Process');
      expect(HostPlatform.primaryModifier(HostOs.macos), 'cmd');
      expect(HostPlatform.primaryModifier(HostOs.linux), 'ctrl');
      expect(HostPlatform.primaryModifier(HostOs.windows), 'ctrl');
    });

    test('parameterizes system, command, worker and routine prompts cleanly', () {
      final macSys = systemPromptFor(HostOs.macos);
      expect(macSys, contains("on the user's Mac."));
      expect(macSys, contains('run_command open (open URL, open -a App)'));
      expect(macSys, contains("osascript -e 'set volume output volume 0'"));

      final linuxSys = systemPromptFor(HostOs.linux);
      expect(linuxSys, contains("on the user's Linux PC."));
      expect(linuxSys, contains('(bash, home dir)'));
      expect(linuxSys, contains('run_command (xdg-open URL, gtk-launch App)'));
      expect(linuxSys, contains('pactl set-sink-mute @DEFAULT_SINK@ 1'));
      expect(linuxSys, isNot(contains('osascript')));

      final winSys = systemPromptFor(HostOs.windows);
      expect(winSys, contains("on the user's Windows PC."));
      expect(winSys, contains('(PowerShell, home dir)'));
      expect(winSys, contains('run_command (Start-Process URL, Start-Process App)'));
      expect(winSys, contains('WScript.Shell'));
      expect(winSys, isNot(contains('osascript')));

      expect(CommandTools.toolsFor(HostOs.macos).first.description, contains('zsh command on the Mac (login shell'));
      expect(CommandTools.toolsFor(HostOs.linux).first.description, contains('bash command on the Linux PC (login shell'));
      expect(
        CommandTools.toolsFor(HostOs.windows).first.description,
        allOf(contains('PowerShell command on the Windows PC (cwd home'), isNot(contains('login shell'))),
      );

      final linuxWorker = Workers.systemPromptFor(BrainProvider.claude, os: HostOs.linux);
      expect(linuxWorker, contains("on the user's Linux PC."));
      expect(linuxWorker, contains('(Linux PC apps,'));
      final winComputer = Workers.computerPromptFor(BrainProvider.claude, os: HostOs.windows);
      expect(winComputer, contains('On the Windows PC, read ui_tree first'));
      expect(winComputer, contains('ctrl+l, ctrl+w'));
      expect(winComputer, contains('(Start-Process)'));
      expect(winComputer, isNot(contains('cmd+l')));

      expect(Routines.toolsFor(HostOs.macos).first.description, contains('local zsh'));
      expect(Routines.toolsFor(HostOs.linux).first.description, contains('local bash'));
      expect(Routines.toolsFor(HostOs.windows).first.description, contains('local PowerShell'));
    });
  });

  group('Windows icacls ACL hardening helpers', () {
    test('parses whoami SID and builds owner principal and icacls args', () {
      expect(
        HostPlatform.parseWhoamiUserSid('"DESKTOP\\alex","S-1-5-21-123456-7890-1111-1001"\r\n'),
        'S-1-5-21-123456-7890-1111-1001',
      );
      expect(HostPlatform.parseWhoamiUserSid('no sid here'), isNull);
      expect(HostPlatform.windowsOwnerPrincipal(sid: 'S-1-5-21-999-1000'), '*S-1-5-21-999-1000');
      expect(HostPlatform.windowsOwnerPrincipal(sid: '*S-1-5-21-999-1000'), '*S-1-5-21-999-1000');
      expect(
        HostPlatform.windowsOwnerPrincipal(env: {'USERDOMAIN': 'CORP', 'USERNAME': 'alex'}),
        r'CORP\alex',
      );
      expect(HostPlatform.windowsOwnerPrincipal(env: {'USERNAME': 'alex'}), 'alex');
      expect(HostPlatform.windowsOwnerPrincipal(env: const {}), isNull);

      expect(
        HostPlatform.windowsRestrictArgs(r'C:\data\secret.bin', '*S-1-5-21-1001', isDirectory: false),
        [r'C:\data\secret.bin', '/inheritance:r', '/grant:r', '*S-1-5-21-1001:(F)'],
      );
      expect(
        HostPlatform.windowsRestrictArgs(r'C:\data\vault', '*S-1-5-21-1001', isDirectory: true),
        [r'C:\data\vault', '/inheritance:r', '/grant:r', '*S-1-5-21-1001:(OI)(CI)(F)'],
      );
      expect(
        HostPlatform.windowsResetArgs(r'C:\data\vault\sub'),
        [r'C:\data\vault\sub', '/reset', '/T', '/C', '/Q'],
      );
    });

    test('restrictWindowsPath and tightenWindowsTree invoke expected icacls sequence', () async {
      final calls = <(String, List<String>)>[];
      Future<ProcessResult> fakeRun(String exe, List<String> args) async {
        calls.add((exe, args));
        if (exe == 'whoami.exe') {
          return ProcessResult(0, 0, '"PC\\alex","S-1-5-21-1-2-3-1001"\r\n', '');
        }
        return ProcessResult(0, 0, 'Successfully processed 1 files', '');
      }

      final fileRes = await HostPlatform.restrictWindowsPath(
        r'C:\data\key',
        isDirectory: false,
        runProcess: fakeRun,
      );
      expect(fileRes.exitCode, 0);
      expect(calls[0].$1, 'whoami.exe');
      expect(calls[1].$1, 'icacls.exe');
      expect(calls[1].$2, [r'C:\data\key', '/inheritance:r', '/grant:r', '*S-1-5-21-1-2-3-1001:(F)']);

      calls.clear();
      final emptyRes = await HostPlatform.tightenWindowsTree(
        r'C:\data\empty',
        principal: '*S-1-5-21-1-2-3-1001',
        children: const [],
        runProcess: fakeRun,
      );
      expect(emptyRes.exitCode, 0);
      expect(calls, hasLength(1));
      expect(calls[0].$2, [r'C:\data\empty', '/inheritance:r', '/grant:r', '*S-1-5-21-1-2-3-1001:(OI)(CI)(F)']);

      calls.clear();
      final treeRes = await HostPlatform.tightenWindowsTree(
        r'C:\data\vault',
        principal: '*S-1-5-21-1-2-3-1001',
        children: const [r'C:\data\vault\sub', r'C:\data\vault\vault.bin'],
        runProcess: fakeRun,
      );
      expect(treeRes.exitCode, 0);
      expect(calls, hasLength(3));
      expect(calls[0].$2, [r'C:\data\vault', '/inheritance:r', '/grant:r', '*S-1-5-21-1-2-3-1001:(OI)(CI)(F)']);
      expect(calls[1].$2, [r'C:\data\vault\sub', '/reset', '/T', '/C', '/Q']);
      expect(calls[2].$2, [r'C:\data\vault\vault.bin', '/reset', '/T', '/C', '/Q']);

      // Propagates icacls errors without running further child resets.
      calls.clear();
      final failRes = await HostPlatform.tightenWindowsTree(
        r'C:\data\vault',
        principal: '*S-1-5-21-1-2-3-1001',
        children: const [r'C:\data\vault\a', r'C:\data\vault\b'],
        runProcess: (exe, args) async {
          calls.add((exe, args));
          if (args.first == r'C:\data\vault\a') {
            return ProcessResult(0, 5, '', 'Access is denied');
          }
          return ProcessResult(0, 0, '', '');
        },
      );
      expect(failRes.exitCode, 5);
      expect(calls, hasLength(2));

      // Missing principal returns a clear non-zero ProcessResult.
      final missingRes = await HostPlatform.restrictWindowsPath(
        r'C:\data\key',
        isDirectory: false,
        env: const {},
        runProcess: (exe, args) async => ProcessResult(0, 1, '', 'unavailable'),
      );
      expect(missingRes.exitCode, 1);
      expect('${missingRes.stderr}', contains('Windows user principal'));
    });

    test('applies live icacls ACLs on Windows', () async {
      final dir = await Directory.systemTemp.createTemp('minerva-acl-');
      addTearDown(() => dir.delete(recursive: true));
      final sub = await Directory('${dir.path}\\nested').create();
      final file = File('${sub.path}\\secret.txt')..writeAsStringSync('x');

      expect(await HostPlatform.restrictFile(file.path), isTrue);
      final tree = await HostPlatform.tightenTree(dir.path);
      expect(tree?.exitCode, 0);

      final inspect = await Process.run('icacls.exe', [dir.path]);
      expect(inspect.exitCode, 0);
      expect('${inspect.stdout}', contains('(OI)(CI)(F)'));
    }, skip: Platform.isWindows ? false : 'Windows only');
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

    test('SecretStore.platform falls back to FileSecrets when minerva/keychain is absent', () async {
      final dir = await Directory.systemTemp.createTemp('minerva-secret-fallback-');
      addTearDown(() => dir.delete(recursive: true));
      final store = await SecretStore.platform(dir.path);
      expect(store, isA<FileSecrets>());
      expect(store.kind, contains(dir.path));
    });

    test('HostPlatform.convertImage converts PNG to JPEG cleanly', () async {
      final dir = await Directory.systemTemp.createTemp('minerva-convert-');
      addTearDown(() => dir.delete(recursive: true));
      final input = File('${dir.path}${Platform.pathSeparator}dot.png')
        ..writeAsBytesSync(base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==',
        ));
      final output = '${dir.path}${Platform.pathSeparator}dot.jpg';
      final res = await HostPlatform.convertImage(input.path, output, format: 'jpeg', maxDimension: 128);
      if (Platform.isMacOS || res.ok) {
        expect(res.ok, isTrue, reason: res.error);
        final bytes = await File(output).readAsBytes();
        expect(bytes.sublist(0, 2), [0xFF, 0xD8]);
      } else {
        expect(res.error, contains('no image converter found'));
      }
    });

    test('PhoneCallWorker supports Linux ttyACM and Windows USERPROFILE defaults', () {
      expect(PhoneCallWorker.serialPortPrefixes, contains('ttyACM'));
      expect(
        PhoneCallWorker.defaultExecutable(environment: {'USERPROFILE': r'C:\Users\alex'}),
        r'C:\Users\alex/.local/bin/minerva-call',
      );
    });
  });

  group('Process group isolation and start-time checks', () {
    test('isolateProcess wraps with perl on POSIX, falls back to setsid or direct, and leaves Windows unchanged', () {
      final mac = HostPlatform.isolateProcess(
        '/bin/zsh',
        ['-lc', 'echo hi'],
        os: HostOs.macos,
        env: const {},
        fileExists: (p) => p == '/usr/bin/perl',
      );
      expect(mac.isolated, isTrue);
      expect(mac.executable, '/usr/bin/perl');
      expect(mac.args.sublist(0, 4), ['-e', mac.args[1], '--', '/bin/zsh']);
      expect(mac.args[1], contains('setpgrp(0, 0)'));
      expect(mac.args.sublist(4), ['-lc', 'echo hi']);

      // Already-wrapped invocation is not double-wrapped.
      final twice = HostPlatform.isolateProcess(
        mac.executable,
        mac.args,
        os: HostOs.macos,
        env: const {},
        fileExists: (p) => p == '/usr/bin/perl',
      );
      expect(twice.executable, mac.executable);
      expect(twice.args, mac.args);

      final linuxSetsid = HostPlatform.isolateProcess(
        '/bin/bash',
        ['-lc', 'echo hi'],
        os: HostOs.linux,
        env: const {},
        fileExists: (p) => p == '/usr/bin/setsid',
      );
      expect(linuxSetsid.isolated, isTrue);
      expect(linuxSetsid.executable, '/usr/bin/setsid');
      expect(linuxSetsid.args, ['/bin/bash', '-lc', 'echo hi']);

      final fallback = HostPlatform.isolateProcess(
        '/bin/sh',
        ['-c', 'echo hi'],
        os: HostOs.linux,
        env: const {},
        fileExists: (_) => false,
      );
      expect(fallback.isolated, isFalse);
      expect(fallback.executable, '/bin/sh');
      expect(fallback.args, ['-c', 'echo hi']);

      final win = HostPlatform.isolateProcess(
        'powershell.exe',
        ['-Command', 'Write-Output hi'],
        os: HostOs.windows,
        env: const {},
        fileExists: (_) => true,
      );
      expect(win.isolated, isFalse);
      expect(win.executable, 'powershell.exe');
    });

    test('parses Linux /proc/<pid>/stat and POSIX ps stat+lstart tokens', () {
      const linuxStat = '1234 (my (weird) proc) S 1 1234 1234 0 -1 4194304 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 100';
      expect(HostPlatform.parseLinuxProcStatStart(linuxStat), 'proc:987654');
      const linuxZombie = '1234 (dead) Z 1 1234 1234 0 -1 4194304 100 0 0 0 1 2 0 0 20 0 1 0 987654 1000 100';
      expect(HostPlatform.parseLinuxProcStatStart(linuxZombie), isNull);

      expect(HostPlatform.parsePsStatLstart('S    Tue Dec 29 19:46:06 2026'), 'Tue Dec 29 19:46:06 2026');
      expect(HostPlatform.parsePsStatLstart('Z+   Tue Dec 29 19:46:06 2026'), isNull);
      expect(HostPlatform.parsePsStatLstart('   '), isNull);
    });

    test('terminateVerifiedProcess refuses to signal mismatched start time (PID reuse)', () async {
      var killed = false;
      final res = await HostPlatform.terminateVerifiedProcess(
        targetPid: 424242,
        expectedStart: 'Tue Dec 29 19:00:00 2026',
        startTimeOfSync: (_) => 'Tue Dec 29 20:00:00 2026',
        killTree: (target, {signal = ProcessSignal.sigkill}) async {
          killed = true;
        },
      );
      expect(res, isFalse);
      expect(killed, isFalse);
    });
  });
}
