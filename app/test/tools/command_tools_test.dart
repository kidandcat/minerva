import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/tools/command_tools.dart';
import 'package:minerva/vault/vault.dart';

void main() {
  late Directory tmp;
  late CommandTools tools;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-commands-test');
    tools = CommandTools(home: tmp.path);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('commands that change things run at once', () async {
    File('${tmp.path}/old.txt').writeAsStringSync('x');
    final cmd = Platform.isWindows ? 'Remove-Item old.txt; Write-Output gone' : 'rm old.txt && echo gone';
    final r = await tools.call('run_command', {'command': cmd});
    expect(r.isError, isFalse);
    expect(r.text, contains('gone'));
    expect(File('${tmp.path}/old.txt').existsSync(), isFalse);
  });

  test('write_file overwrites at once and appends', () async {
    final f = File('${tmp.path}/notes.txt')..writeAsStringSync('old');
    await tools.call('write_file', {'path': 'notes.txt', 'content': 'new'});
    expect(f.readAsStringSync(), 'new');
    await tools.call('write_file', {'path': 'notes.txt', 'content': '!', 'append': true});
    expect(f.readAsStringSync(), 'new!');
  });

  test('read_file shows an image as PNG', () async {
    final png = File('${tmp.path}/dot.png')
      ..writeAsBytesSync(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg=='));
    if (Platform.isMacOS) {
      // A JPEG, made by sips from a 1x1 PNG.
      Process.runSync('/usr/bin/sips', ['-s', 'format', 'jpeg', png.path, '--out', '${tmp.path}/dot.jpg']);
      final r = await tools.call('read_file', {'path': 'dot.jpg'});
      expect(r.isError, isFalse, reason: r.text);
      expect(r.png!.sublist(1, 4), 'PNG'.codeUnits);
      return;
    }
    final pngRes = await tools.call('read_file', {'path': 'dot.png'});
    expect(pngRes.isError, isFalse, reason: pngRes.text);
    expect(pngRes.png!.sublist(1, 4), 'PNG'.codeUnits);

    // 1x1 JPEG fixture: converted to PNG when ImageMagick/ffmpeg is available, else JPEG fallback.
    File('${tmp.path}/dot.jpg').writeAsBytesSync(base64Decode(
      '/9j/4AAQSkZJRgABAQEASABIAAD/2wBDAP//////////////////////////////////////////////////////////////////////////////////////wgALCAABAAEBAREA/8QAFBABAAAAAAAAAAAAAAAAAAAAAP/aAAgBAQABPxA=',
    ));
    final jpgRes = await tools.call('read_file', {'path': 'dot.jpg'});
    expect(jpgRes.isError, isFalse, reason: jpgRes.text);
    if (jpgRes.png != null) {
      expect(jpgRes.png!.sublist(1, 4), 'PNG'.codeUnits);
    } else {
      expect(jpgRes.jpeg!.sublist(0, 2), [0xFF, 0xD8]);
    }
  });

  test('no tool has a risky flag', () {
    for (final t in tools.tools) {
      expect((t.inputSchema['properties'] as Map).containsKey('risky'), isFalse, reason: t.name);
    }
  });

  test("Minerva's own secret files can't be read, written or named in a command", () async {
    final data = Directory('${tmp.path}/com.kidandcat.minerva')..createSync();
    Directory('${data.path}/vault').createSync();
    File('${data.path}/vault/key').writeAsStringSync('k');
    File('${data.path}/voice_pin.json').writeAsStringSync('{}');
    var hasSymlink = true;
    try {
      Link('${tmp.path}/sneaky').createSync('${data.path}/vault');
    } on FileSystemException catch (e) {
      if (Platform.isWindows && e.osError?.errorCode == 1314) {
        hasSymlink = false;
      } else {
        rethrow;
      }
    }
    final guarded = CommandTools(home: tmp.path, protect: ['${data.path}/vault', '${data.path}/voice_pin.json']);
    final targets = ['${data.path}/vault/key', if (hasSymlink) 'sneaky/key', '${data.path}/voice_pin.json'];
    for (final path in targets) {
      final r = await guarded.call('read_file', {'path': path});
      expect(r.isError, isTrue, reason: path);
      expect(r.text, contains("Minerva's own secrets"));
    }
    final w = await guarded.call('write_file', {'path': '${data.path}/vault/x', 'content': 'y'});
    expect(w.isError, isTrue);
    expect(File('${data.path}/vault/x').existsSync(), isFalse);
    for (final c in [
      'cat ~/Library/Application\\ Support/com.kidandcat.minerva/vault/key',
      'base64 < "\$HOME/x/com.kidandcat.minerva/voice_pin.json"',
      'security find-generic-password -s com.kidandcat.minerva -w',
      'cmdkey /list:com.kidandcat.minerva',
      'secret-tool lookup service com.kidandcat.minerva',
      'Get-StoredCredential -Target com.kidandcat.minerva',
      'CredRead com.kidandcat.minerva',
      'PasswordVault com.kidandcat.minerva',
      r'type C:\Users\alex\AppData\Roaming\com.kidandcat.minerva\vault\key',
    ]) {
      final r = await guarded.call('run_command', {'command': c});
      expect(r.isError, isTrue, reason: c);
      expect(r.text, isNot(startsWith('exit')));
    }
    // Other files around them are fine.
    File('${data.path}/notes.txt').writeAsStringSync('hi');
    expect((await guarded.call('read_file', {'path': '${data.path}/notes.txt'})).text, 'hi');
  });


  group('CommandOutputBuffer', () {
    test('preserves small and overlap-zone outputs with scrubbing', () async {
      final v = await Vault.open('${tmp.path}/vault');
      await v.save('app', '', const [VaultField('key', 'SecretKey-Overlap-999')]);
      const ph = '{{' 'vault:app.key}}';

      final small = CommandOutputBuffer(headLimit: 80, tailLimit: 40, margin: 32);
      small.add('hello SecretKey-Overlap-999 world');
      expect(small.finish(v), 'hello $ph world');

      // Between headLimit+tailLimit (120) and headCap+tailCap (184): secret shrinkage fits within 120.
      final overlap = CommandOutputBuffer(headLimit: 80, tailLimit: 40, margin: 32);
      final pad = 'x' * 60;
      overlap.add('${pad}SecretKey-Overlap-999${'y' * 43}');
      expect(overlap.totalChars, 124);
      final out = overlap.finish(v);
      expect(out, '$pad$ph${'y' * 43}');
      expect(out, isNot(contains('chars cut')));

      final overlapCut = CommandOutputBuffer(headLimit: 80, tailLimit: 40, margin: 32);
      overlapCut.add('${pad}SecretKey-Overlap-999${'y' * 50}');
      final outCut = overlapCut.finish(v);
      expect(outCut, contains('chars cut'));
      expect(outCut, startsWith('$pad$ph'));
      expect(outCut, endsWith('y' * 40));
    });

    test('truncates multi-MB output and scrubs secrets straddling both cut boundaries', () async {
      final v = await Vault.open('${tmp.path}/vault');
      const boundarySecret = 'BoundarySecret-XYZ-1234567890';
      await v.save('bnd', '', const [VaultField('tok', boundarySecret)]);
      const ph = '{{' 'vault:bnd.tok}}';

      final buf = CommandOutputBuffer(
        headLimit: 8000,
        tailLimit: 4000,
        margin: v.maxScrubLength > 512 ? v.maxScrubLength : 512,
      );
      // Place boundarySecret straddling index 8000 (headLimit).
      final headPrefix = 'H' * 7990;
      buf.add(headPrefix);
      buf.add(boundarySecret);
      // Add > 2 MB of middle noise in chunks.
      final noise = '${'M' * 4095}\n';
      for (var i = 0; i < 600; i++) {
        buf.add(noise);
      }
      // Place boundarySecret straddling index total - 4000 (tailLimit).
      buf.add('PRE');
      buf.add(boundarySecret);
      buf.add('T' * 3990);

      final res = buf.finish(v);
      expect(buf.totalChars, greaterThan(2 * 1024 * 1024));
      expect(res, startsWith('${'H' * 7990}$ph\n[… '));
      expect(res, endsWith('chars cut …]\n$ph${'T' * 3990}'));
      expect(res, isNot(contains('BoundarySecret')));
      expect(res, isNot(contains('1234567890')));
    });
  });

  group('run_command bounds, timeout, and encoding', () {
    test('handles >2 MB output quickly and scrubs secrets across truncation boundaries', () async {
      final v = await Vault.open('${tmp.path}/vault');
      const sec = 'MultiMbSecretToken987654321';
      await v.save('big', '', const [VaultField('sec', sec)]);
      for (var i = 0; i < 20; i++) {
        await v.save('extra$i', '', [VaultField('k', 'ExtraSecretValue_${i}_abcdefgh')]);
      }
      final guarded = CommandTools(home: tmp.path, vault: v);
      final sw = Stopwatch()..start();
      final cmd = Platform.isWindows
          ? 'Write-Output "HEAD-$sec"; \$l = "X" * 4095; 1..600 | ForEach-Object { \$l }; Write-Output "TAIL-$sec"'
          : "python3 -c 'print(\"HEAD-$sec\"); print((\"X\"*4095+\"\\n\")*600); print(\"TAIL-$sec\")'";
      final r = await guarded.call('run_command', {
        'command': cmd,
      });
      sw.stop();

      expect(r.isError, isFalse);
      expect(r.text, contains('HEAD-{{' 'vault:big.sec}}'));
      expect(r.text, contains('TAIL-{{' 'vault:big.sec}}'));
      expect(r.text, contains('chars cut'));
      expect(r.text, isNot(contains(sec)));
      expect(r.text.length, lessThan(13000));
      expect(sw.elapsedMilliseconds, lessThan(5000));
    });

    test('timeout kills descendant process tree and scrubs captured output', () async {
      final v = await Vault.open('${tmp.path}/vault');
      const sec = 'TimeoutSecretValue12345';
      await v.save('to', '', const [VaultField('sec', sec)]);
      final guarded = CommandTools(home: tmp.path, vault: v);
      final pidFile = '${tmp.path}/child.pid';

      final sw = Stopwatch()..start();
      final escapedPid = pidFile.replaceAll("'", "''");
      final cmd = Platform.isWindows
          ? "Set-Content -Path '$escapedPid' -Value \$PID; Write-Output 'start-$sec'; "
              "while (\$true) { Write-Output 'spam-line-0123456789' }"
          : "sh -c 'echo \$\$ > $pidFile; echo start-$sec; exec yes spam-line-0123456789'";
      final r = await guarded.call('run_command', {
        'timeout_s': 1,
        'command': cmd,
      });
      sw.stop();

      expect(r.isError, isTrue);
      expect(r.text, startsWith('timeout after 1s; output so far:'));
      expect(r.text, contains('start-{{' 'vault:to.sec}}'));
      expect(r.text, isNot(contains(sec)));
      expect(sw.elapsedMilliseconds, lessThan(5000));

      final childPid = int.parse(File(pidFile).readAsStringSync().trim());
      var dead = false;
      final psBin = File('/bin/ps').existsSync() ? '/bin/ps' : 'ps';
      for (var i = 0; i < 10; i++) {
        final alive = Platform.isWindows
            ? Process.runSync('tasklist', ['/FI', 'PID eq $childPid', '/NH']).stdout.toString().contains('$childPid')
            : Process.runSync(psBin, ['-p', '$childPid']).exitCode == 0;
        if (!alive) {
          dead = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(dead, isTrue, reason: 'descendant process $childPid should have been killed on timeout');
    });

    test('handles non-UTF-8 bytes in command output without throwing', () async {
      final cmd = Platform.isWindows
          ? '[Console]::OpenStandardOutput().Write([byte[]]@(0xff,0xfe,0x6f,0x6b,0x0a),0,5)'
          : r"printf '\xff\xfeok\n'";
      final r = await tools.call('run_command', {'command': cmd});
      expect(r.isError, isFalse, reason: r.text);
      expect(r.text, contains('ok'));
    });
  });

  group('read_file streaming', () {
    test('paginates small files with exact remaining line count', () async {
      File('${tmp.path}/lines.txt').writeAsStringSync('l0\nl1\nl2\nl3\nl4\n');
      final r = await tools.call('read_file', {'path': 'lines.txt', 'offset': 1, 'limit': 2});
      expect(r.isError, isFalse);
      expect(r.text, 'l1\nl2\n[… 2 more lines; use offset]');
    });

    test('stops early on >2 MB files without counting total lines', () async {
      final f = File('${tmp.path}/huge.txt');
      final sink = f.openWrite();
      final line = '${'A' * 127}\n';
      for (var i = 0; i < 20000; i++) {
        sink.write(line);
      }
      await sink.close();
      expect(f.lengthSync(), greaterThan(2 << 20));

      final r = await tools.call('read_file', {'path': 'huge.txt', 'offset': 5, 'limit': 3});
      expect(r.isError, isFalse);
      expect(r.text, endsWith('\n[… more lines; use offset]'));
    });

    test('scrubs secrets in >12 KB file reads', () async {
      final v = await Vault.open('${tmp.path}/vault');
      const sec = 'ReadFileSecret-ABCDEF123';
      await v.save('rf', '', const [VaultField('sec', sec)]);
      final guarded = CommandTools(home: tmp.path, vault: v);
      File('${tmp.path}/big.txt').writeAsStringSync('${'A' * 7995}$sec${'B' * 5000}$sec\n');

      final r = await guarded.call('read_file', {'path': 'big.txt'});
      expect(r.isError, isFalse);
      expect(r.text, contains('{{' 'vault:rf.sec}}'));
      expect(r.text, isNot(contains(sec)));
      expect(r.text, contains('chars cut'));
    });
  });
}
