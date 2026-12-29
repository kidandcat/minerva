import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/computer/computer.dart';
import 'package:minerva/computer/computer_tools.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/tools/command_tools.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/vault/vault_tools.dart';

import '../support/file_mode.dart';

const _secret = 'S3cr3t-Test-123';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late String dir;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-vault-test');
    dir = '${tmp.path}/vault';
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  Future<Vault> github() async {
    final v = await Vault.open(dir);
    await v.save('GitHub', 'GitHub login', const [
      VaultField('username', 'jdoe', secret: false),
      VaultField('password', _secret),
    ]);
    return v;
  }

  group('storage', () {
    test('nothing is created until the first save', () async {
      final v = await Vault.open(dir);
      expect(v.credentials, isEmpty);
      expect(v.loadError, isNull);
      expect(Directory(dir).existsSync(), isFalse);
    });

    test('round trip: encrypted on disk, key 0600, dir 0700', () async {
      await github();
      final key = File('$dir/key');
      final data = File('$dir/vault.bin');
      expect(key.lengthSync(), 32);
      expectPosixMode(dir, '700');
      expectPosixMode(key.path, '600');
      expectPosixMode(data.path, '600');
      // No plaintext on disk, and no temp files left over.
      final bytes = data.readAsBytesSync();
      expect(latin1.decode(bytes).contains(_secret), isFalse);
      expect(latin1.decode(bytes).contains('username'), isFalse);
      expect(Directory(dir).listSync().map((e) => HostPlatform.baseName(e.path)).toSet(), {'key', 'vault.bin'});

      final again = await Vault.open(dir);
      expect(again.loadError, isNull);
      expect(again.value('github', 'password'), _secret);
      expect(again.value('github', 'username'), 'jdoe');
      expect(again['github']!.description, 'GitHub login');
    });

    test('saving again merges fields and keeps the key', () async {
      final v = await github();
      final key = File('$dir/key').readAsBytesSync();
      await v.save('github', '', const [VaultField('token', 'ghp_abcdef'), VaultField('password', '')]);
      final again = await Vault.open(dir);
      expect(again['github']!.fields.map((f) => f.name), containsAll(['username', 'password', 'token']));
      expect(again.value('github', 'password'), _secret);
      expect(again['github']!.description, 'GitHub login');
      expect(File('$dir/key').readAsBytesSync(), key);
    });

    test('delete', () async {
      final v = await github();
      expect(await v.delete('github'), isTrue);
      expect(await v.delete('github'), isFalse);
      expect((await Vault.open(dir)).credentials, isEmpty);
    });

    test('a deleted credential stays in the trash for 30 days', () async {
      final v = await github();
      await v.delete('github');
      final again = await Vault.open(dir);
      expect(again.credentials, isEmpty);
      expect(again.trash.map((t) => t.$1.name), ['github']);
      // Its values are still scrubbed after a restart.
      expect(again.scrub(_secret), '{{vault:github.password}}');
      expect(await again.restore('GitHub'), isTrue);
      expect(again.value('github', 'password'), _secret);
      expect(again.trash, isEmpty);
      expect((await Vault.open(dir)).value('github', 'password'), _secret);
      expect(await again.restore('gitlab'), isFalse);
    });

    test('the trash forgets after 30 days, and a restore never overwrites', () async {
      final v = await github();
      await v.delete('github');
      await v.save('github', 'new', [const VaultField('token', 'abcdefgh')]);
      expect(v.trash, isEmpty, reason: 'saved again: the old copy is dropped');
      await v.delete('github');
      await v.save('github', 'newer', [const VaultField('token', 'ijklmnop')]);
      expect(() => v.restore('github'), throwsA(isA<VaultException>()));
      await v.delete('github');
      final start = DateTime.now();
      v.now = () => start.add(const Duration(days: 31));
      expect(v.trash, isEmpty);
      expect(await v.restore('github'), isFalse);
    });

    test('a wrong key or a modified file does not open', () async {
      await github();
      final data = File('$dir/vault.bin');
      final good = data.readAsBytesSync();
      final bad = Uint8List.fromList(good)..[good.length - 1] ^= 1;
      data.writeAsBytesSync(bad);
      final v = await Vault.open(dir);
      expect(v.loadError, contains('does not match'));
      expect(v.credentials, isEmpty);
      await expectLater(v.save('x', '', const [VaultField('a', 'bbbb')]), throwsA(isA<VaultException>()));
      // The unreadable file is left alone.
      expect(data.readAsBytesSync(), bad);
    });

    test('encrypt and decrypt', () async {
      final key = SecretKey(List<int>.generate(32, (i) => i));
      final sealed = await Vault.encrypt(utf8.encode('hello'), key);
      expect(utf8.decode(await Vault.decrypt(sealed, key)), 'hello');
      final other = SecretKey(List<int>.generate(32, (i) => i + 1));
      await expectLater(Vault.decrypt(sealed, other), throwsA(isA<VaultException>()));
      // A fresh nonce every time.
      expect(await Vault.encrypt(utf8.encode('hello'), key), isNot(sealed));
    });
  });

  group('placeholders', () {
    test('substitute fills values and names unknown ones', () async {
      final v = await github();
      expect(v.substitute('user={{vault:github.username}} pass={{ vault:github.password }}'),
          'user=jdoe pass=$_secret');
      expect(
        () => v.substitute('{{vault:github.pin}} {{vault:gitlab.token}}'),
        throwsA(isA<VaultException>().having((e) => e.message, 'message',
            allOf(contains('{{vault:github.pin}}'), contains('{{vault:gitlab.token}}')))),
      );
      expect(v.substitute('no placeholders'), 'no placeholders');
    });

    test('commands get environment variable references that fit the quoting', () async {
      final v = await github();
      final (cmd, env) = v.commandWithEnv(
          "a {{vault:github.password}} \"b {{vault:github.password}}\" 'c {{vault:github.username}}'");
      expect(cmd, contains(r'a "${MINERVA_VAULT_1}" "b ${MINERVA_VAULT_1}"'));
      expect(cmd, contains(r"""'c '"${MINERVA_VAULT_2}"''"""));
      expect(cmd.contains(_secret), isFalse);
      expect(env, {'MINERVA_VAULT_1': _secret, 'MINERVA_VAULT_2': 'jdoe'});
    });

    test('run_command: the value reaches the command, not its text, and is scrubbed', () async {
      final v = await github();
      final tools = CommandTools(home: tmp.path, vault: v);
      const pw = '{{' 'vault:github.password}}';
      const pin = '{{' 'vault:github.pin}}';
      if (Platform.isWindows) {
        var r = await tools.call('run_command', {'command': 'Write-Output ($pw).Length'});
        expect(r.isError, isFalse, reason: r.text);
        expect(r.text.trim().split(RegExp(r'\s+')).last, '${_secret.length}');

        r = await tools.call('run_command', {
          'command': 'Write-Output $pw; Write-Output "x$pw"; Write-Output (\'$pw\')',
        });
        expect(r.text.contains(_secret), isFalse);
        expect(pw.allMatches(r.text).length, 3, reason: r.text);

        r = await tools.call('run_command', {'command': 'echo $pin'});
        expect(r.isError, isTrue);
        expect(r.text, contains(pin));
        return;
      }
      var r = await tools.call('run_command', {'command': 'printf %s {{vault:github.password}} | wc -c'});
      expect(r.isError, isFalse, reason: r.text);
      expect(r.text.trim().split(RegExp(r'\s+')).last, '${_secret.length}');

      r = await tools.call('run_command', {
        'command': "echo {{vault:github.password}}; echo \"x{{vault:github.password}}\"; echo '{{vault:github.password}}'",
      });
      expect(r.text.contains(_secret), isFalse);
      expect('{{vault:github.password}}'.allMatches(r.text).length, 3, reason: r.text);

      // The command line itself does not hold the value.
      r = await tools.call('run_command', {'command': r'ps -o args= -p $$; echo {{vault:github.password}} >/dev/null'});
      expect(r.text.contains(_secret), isFalse);

      r = await tools.call('run_command', {'command': 'echo {{vault:github.pin}}'});
      expect(r.isError, isTrue);
      expect(r.text, contains('{{vault:github.pin}}'));
    });

    test('write_file writes the value; its result does not', () async {
      final v = await github();
      final tools = CommandTools(home: tmp.path, vault: v);
      final r = await tools.call('write_file', {'path': 'cfg.env', 'content': 'PASS={{vault:github.password}}\n'});
      expect(r.isError, isFalse);
      expect(r.text.contains(_secret), isFalse);
      expect(File('${tmp.path}/cfg.env').readAsStringSync(), 'PASS=$_secret\n');
      final read = v.scrubResult(await tools.call('read_file', {'path': 'cfg.env'}));
      expect(read.text, 'PASS={{vault:github.password}}');
      final bad = await tools.call('write_file', {'path': 'x', 'content': '{{vault:nope.x}}'});
      expect(bad.isError, isTrue);
      expect(File('${tmp.path}/x').existsSync(), isFalse);
    });

    test('type_text types the value and does not echo it', () async {
      final v = await github();
      const channel = MethodChannel(Computer.channelName);
      final typed = <String>[];
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (c) async {
        if (c.method != 'type') throw MissingPluginException();
        final text = (c.arguments as Map)['text'] as String;
        typed.add(text);
        return 'typed ${text.length} characters';
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final tools = ComputerTools(settle: Duration.zero, vault: v);
      final r = await tools.call('type_text', {'text': '{{vault:github.password}}\n'});
      expect(typed.single, '$_secret\n');
      expect(r.text.contains('${_secret.length + 1}'), isFalse);
      expect(r.text.contains(_secret), isFalse);
      final bad = await tools.call('type_text', {'text': '{{vault:github.nope}}'});
      expect(bad.isError, isTrue);
      expect(typed, hasLength(1));
    });
  });

  group('redaction', () {
    test('secret values become placeholders, also escaped; short and non-secret ones stay', () async {
      final v = await github();
      await v.save('pin', '', const [VaultField('code', '123')]);
      await v.save('api', '', const [VaultField('key', 'a"b/c d')]);
      expect(v.scrub('pw $_secret!'), 'pw {{vault:github.password}}!');
      expect(v.scrub(jsonEncode({'k': 'a"b/c d'})), '{"k":"{{vault:api.key}}"}');
      expect(v.scrub('https://x/?k=${Uri.encodeComponent('a"b/c d')}'), 'https://x/?k={{vault:api.key}}');
      expect(v.scrub('user jdoe code 123'), 'user jdoe code 123');
      final r = v.scrubResult(const ToolResult('out $_secret', isError: true));
      expect(r.text, 'out {{vault:github.password}}');
      expect(r.isError, isTrue);
      final y = v.scrubResult(const ToolResult('pw $_secret', yielded: true));
      expect(y.text, 'pw {{vault:github.password}}');
      expect(y.yielded, isTrue);
    });

    test('encoded forms of a value and basic auth are scrubbed too', () async {
      const ph = '{{' 'vault:github.password}}';
      final v = await github();
      final bytes = utf8.encode('$_secret\n');
      expect(v.scrub(base64.encode(bytes)), startsWith(ph));
      expect(v.scrub(base64Url.encode(utf8.encode('${_secret}xyz'))), startsWith(ph));
      final hex = utf8.encode(_secret).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
      expect(v.scrub('dump $hex'), 'dump $ph');
      expect(v.scrub(String.fromCharCodes(_secret.runes.toList().reversed)), ph);
      final basic = base64.encode(utf8.encode('jdoe:$_secret'));
      expect(v.scrub('Authorization: Basic $basic'), isNot(contains(basic.substring(0, 12))));
    });

    test('secrets of the login environment are scrubbed by name', () async {
      final v = await Vault.open(dir);
      v.scrubEnvironment({
        'OPENAI_API_KEY': 'sk-test-0123456789',
        'GITHUB_TOKEN': 'ghp_abcdefghij',
        'PATH': '/usr/bin:/bin',
        'SSH_AUTH_SOCK': '/private/tmp/agent',
        'EDITOR': 'vim-but-long',
      });
      expect(v.scrub('OPENAI_API_KEY=sk-test-0123456789'), 'OPENAI_API_KEY=[secret from the environment: OPENAI_API_KEY]');
      expect(v.scrub('t ghp_abcdefghij'), 't [secret from the environment: GITHUB_TOKEN]');
      expect(v.scrub('/usr/bin:/bin /private/tmp/agent vim-but-long'), '/usr/bin:/bin /private/tmp/agent vim-but-long');
    });

    test('deleted values are still scrubbed until restart', () async {
      final v = await github();
      await v.delete('github');
      expect(v.scrub(_secret), '{{vault:github.password}}');
    });
  });

  group('scrubber range, overlaps, and scale', () {
    test('maxScrubLength is 0 when empty and tracks longest encoded form when populated', () async {
      final empty = await Vault.open(dir);
      expect(empty.maxScrubLength, 0);
      expect(empty.scrubRange('hello world', 0, 11), 'hello world');
      expect(empty.scrubRange('hello world', 6, 11), 'world');
      expect(empty.scrubRange('hello world', 5, 5), '');
      expect(empty.scrubRange('hello world', 8, 3), '');

      final v = await github();
      // Hex form is 2x UTF-8 length, which is the longest generated form.
      expect(v.maxScrubLength, utf8.encode(_secret).length * 2);
    });

    test('scrubRange catches secrets straddling keepStart and keepEnd without leaking cuts', () async {
      final v = await Vault.open(dir);
      const secA = 'AlphaSecretToken12345';
      const secB = 'BetaSecretToken67890';
      await v.save('svc', '', const [
        VaultField('a', secA),
        VaultField('b', secB),
      ]);
      const phA = '{{' 'vault:svc.a}}';
      const phB = '{{' 'vault:svc.b}}';

      // secA straddles keepStart (= 10), secB straddles keepEnd.
      final text = '01234${secA}middle_padding_${secB}tail';
      const keepStart = 10; // inside secA
      final keepEnd = text.indexOf(secB) + 8; // inside secB
      final result = v.scrubRange(text, keepStart, keepEnd);
      expect(result, '${phA}middle_padding_$phB');
      expect(result, isNot(contains('Alpha')));
      expect(result, isNot(contains('Beta')));
      expect(result, isNot(contains('67890')));
    });

    test('scrubRange ignores secrets strictly outside the kept slice', () async {
      final v = await github();
      final text = 'BEFORE $_secret MIDDLE clean-text AFTER $_secret END';
      final start = text.indexOf('MIDDLE');
      final end = text.indexOf(' AFTER');
      expect(v.scrubRange(text, start, end), 'MIDDLE clean-text');
    });

    test('overlapping, adjacent, and self-overlapping secrets resolve deterministically', () async {
      final v = await Vault.open(dir);
      await v.save('ov', '', const [
        VaultField('long', 'abcdef123456'),
        VaultField('short', 'def123'),
        VaultField('right', '123456xyz'),
        VaultField('rep', 'aaaa'),
      ]);
      const phLong = '{{' 'vault:ov.long}}';
      const phRep = '{{' 'vault:ov.rep}}';
      expect(v.scrub('abcdef123456xyz'), '${phLong}xyz');
      expect(v.scrub('abcdef123456abcdef123456'), '$phLong$phLong');
      expect(v.scrub('aaaaaa'), '${phRep}aa');
    });

    test('scrubs 5 MB across 40 credentials in well under a second', () async {
      final v = await Vault.open(dir);
      for (var i = 0; i < 40; i++) {
        await v.save('cred$i', '', [VaultField('secret', 'SecretValue_${i}_AbCdEfGhIjKlMnOpQrStUvWxYz')]);
      }
      final chunk = 'normal log line without secrets 0123456789 abcdefghijklmnopqrstuvwxyz\n' * 64;
      final body = StringBuffer();
      for (var i = 0; i < 1200; i++) {
        body.write(chunk);
      }
      body.write('LEAK=SecretValue_27_AbCdEfGhIjKlMnOpQrStUvWxYz\n');
      final input = body.toString();
      expect(input.length, greaterThan(5 * 1024 * 1024));

      final sw = Stopwatch()..start();
      final scrubbed = v.scrub(input);
      sw.stop();

      expect(scrubbed, endsWith('LEAK={{' 'vault:cred27.secret}}\n'));
      expect(scrubbed, isNot(contains('SecretValue_27_AbCdEfGhIjKlMnOpQrStUvWxYz')));
      expect(sw.elapsedMilliseconds, lessThan(1000));
    });
  });

  group('tools', () {
    test('vault_list shows names and fields, never values', () async {
      final v = await github();
      final r = await VaultTools(v).call('vault_list', {});
      expect(r.text, contains('github — GitHub login'));
      expect(r.text, contains('{{vault:github.password}}'));
      expect(r.text, contains('{{vault:github.username}} (not secret)'));
      expect(r.text.contains(_secret), isFalse);
      expect(r.text.contains('jdoe'), isFalse);
    });

    test('workers get no vault_delete', () async {
      final v = await Vault.open(dir);
      expect(VaultTools(v, worker: true).tools.map((t) => t.name), ['vault_list', 'vault_save']);
      expect(VaultTools(v).tools.map((t) => t.name), ['vault_list', 'vault_save', 'vault_delete', 'vault_restore']);
    });

    group('vault_save', () {
      const key = 'sk-Stitch-0123456789abcdef';

      test('from the clipboard: saved, scrubbed, never in the result', () async {
        final v = await Vault.open(dir);
        final tools = VaultTools(v, worker: true, clipboard: () async => '  $key\n');
        final r = await tools.call('vault_save', {'name': 'Stitch', 'field': 'api_key', 'from_clipboard': true});
        expect(r.isError, isFalse, reason: r.text);
        expect(r.text, contains('{{vault:stitch.api_key}}'));
        expect(r.text, isNot(contains(key)));
        expect(v.value('stitch', 'api_key'), key);
        expect(v['stitch']!.fields.single.secret, isTrue);
        expect(v.scrub('token=$key'), 'token={{vault:stitch.api_key}}');
        // Saved to disk: a new vault reads it back.
        expect((await Vault.open(dir)).value('stitch', 'api_key'), key);
      });

      test('from a file (trimmed), and its other fields are kept', () async {
        final v = await github();
        final f = File('${tmp.path}/token.txt')..writeAsStringSync('$key\n');
        final tools = VaultTools(v, home: tmp.path);
        final r = await tools.call('vault_save', {'name': 'github', 'field': 'token', 'from_file': 'token.txt'});
        expect(r.isError, isFalse, reason: r.text);
        expect(r.text, isNot(contains(key)));
        expect(v.value('github', 'token'), key);
        expect(v.value('github', 'password'), _secret);
        expect(v['github']!.description, 'GitHub login');
        f.deleteSync();
      });

      test('a literal value, not secret when asked', () async {
        final v = await Vault.open(dir);
        final r = await VaultTools(v).call('vault_save', {'name': 'x', 'field': 'user', 'value': 'jdoe', 'secret': false});
        expect(r.text, contains('(not secret)'));
        expect(r.text, isNot(contains('jdoe')));
        expect(v['x']!.fields.single.secret, isFalse);
      });

      test('refuses bad sources, empty values, Minerva\'s own files and silent overwrites', () async {
        final v = await github();
        final big = File('${tmp.path}/big')..writeAsStringSync('a' * (VaultTools.maxFileBytes + 1));
        final tools = VaultTools(v, home: tmp.path, protect: [dir], clipboard: () async => ' \n');
        Future<String> err(Map<String, dynamic> a) async {
          final r = await tools.call('vault_save', {'name': 'github', 'field': 'password', ...a});
          expect(r.isError, isTrue, reason: r.text);
          expect(r.text, isNot(contains(_secret)));
          return r.text;
        }

        expect(await err({}), contains('exactly one source'));
        expect(await err({'value': 'a', 'from_clipboard': true}), contains('exactly one source'));
        expect(await err({'from_clipboard': true}), contains('empty'));
        expect(await err({'from_file': 'missing.txt'}), contains('no file'));
        expect(await err({'from_file': big.path}), contains('KB'));
        expect(await err({'from_file': '$dir/vault.bin'}), contains('Minerva\'s own secrets'));
        expect(await err({'value': 'other-password'}), contains('overwrite true'));
        expect(v.value('github', 'password'), _secret);
        expect((await tools.call('vault_save', {'name': 'bad name', 'field': 'a', 'value': 'v'})).isError, isTrue);
        expect((await tools.call('vault_save', {'name': 'a', 'field': 'a.b', 'value': 'v'})).isError, isTrue);

        // The same value again is fine; another one with overwrite replaces it.
        expect((await tools.call('vault_save', {'name': 'github', 'field': 'password', 'value': _secret})).isError, isFalse);
        final r = await tools.call('vault_save', {'name': 'github', 'field': 'password', 'value': 'N3w-Passw0rd', 'overwrite': true});
        expect(r.isError, isFalse, reason: r.text);
        expect(v.value('github', 'password'), 'N3w-Passw0rd');
      });
    });

    test('vault_list shows the trash and vault_restore empties it', () async {
      final v = await github();
      final tools = VaultTools(v);
      expect((await tools.call('vault_delete', {'name': 'github'})).text, 'deleted credential github');
      final list = (await tools.call('vault_list', {})).text;
      expect(list, contains('no saved credentials'));
      expect(list, contains('deleted (vault_restore brings them back): github until '));
      expect((await tools.call('vault_restore', {'name': 'github'})).text, 'restored credential github');
      expect((await tools.call('vault_list', {})).text, isNot(contains('deleted')));
    });

    test('vault_request becomes a vault form', () {
      final form = VaultTools.requestForm({
        'name': 'GitHub',
        'description': 'Login',
        'fields': [
          {'name': 'username', 'label': 'User', 'secret': false},
          {'name': 'password', 'label': 'Password'},
        ],
      }) as Map;
      expect(form['vault'], 'github');
      expect(form['id'], 'vault-github');
      expect((form['fields'] as List).map((f) => (f as Map)['type']), ['text', 'secret']);
      expect(VaultTools.requestForm({'name': 'bad name', 'fields': []}), startsWith('error:'));
      expect(
        VaultTools.requestForm({
          'name': 'x',
          'fields': [
            {'name': 'a.b'},
          ],
        }),
        startsWith('error:'),
      );
    });
  });

  group('key in a secret store', () {
    test('a key file from an older build moves into the store and is shredded', () async {
      await github();
      final secrets = MemorySecrets();
      final v = await Vault.open(dir, keys: secrets);
      expect(v.loadError, isNull);
      expect(v.value('github', 'password'), _secret);
      expect(File('$dir/key').existsSync(), isFalse);
      expect(base64Decode(secrets.values[Vault.keyName]!).length, 32);
      // Saving again keeps using the stored key, and no key file comes back.
      await v.save('Other', 'x', const [VaultField('token', 'abc')]);
      expect(File('$dir/key').existsSync(), isFalse);
      final again = await Vault.open(dir, keys: secrets);
      expect(again.value('other', 'token'), 'abc');
    });

    test('a new vault writes its key to the store only', () async {
      final secrets = MemorySecrets();
      final v = await Vault.open(dir, keys: secrets);
      await v.save('GitHub', 'GitHub login', const [VaultField('password', _secret)]);
      expect(File('$dir/key').existsSync(), isFalse);
      expect(secrets.values.containsKey(Vault.keyName), isTrue);
    });

    test('a locked store keeps the key file and reports the vault as unreadable', () async {
      await github();
      final secrets = MemorySecrets()..locked = true;
      final v = await Vault.open(dir, keys: secrets);
      expect(v.loadError, isNotNull);
      expect(File('$dir/key').existsSync(), isTrue);
      secrets.locked = false;
      final again = await Vault.open(dir, keys: secrets);
      expect(again.value('github', 'password'), _secret);
    });

    test('data without its key is an error, not a new empty vault', () async {
      await github();
      File('$dir/key').deleteSync();
      final v = await Vault.open(dir, keys: MemorySecrets());
      expect(v.loadError, isNotNull);
    });
  });
}
