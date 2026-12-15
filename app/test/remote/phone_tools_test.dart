import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/phone_tools.dart';
import 'package:minerva/vault/vault.dart';

/// A connected phone that records the tool calls it gets and answers with [reply].
class _FakePhone implements PhoneHost {
  _FakePhone();

  @override
  bool active = true;

  @override
  Map<String, dynamic>? control = {'accessibility': true, 'screenshots': 'accessibility', 'sdk': 34};

  final calls = <(String, Map<String, dynamic>, Duration)>[];
  Map<String, dynamic>? Function(String name, Map<String, dynamic> args) reply = (_, _) => {'text': 'ok'};

  @override
  Future<Map<String, dynamic>?> call(String name, Map<String, dynamic> args,
      {Duration timeout = const Duration(seconds: 10)}) async {
    calls.add((name, args, timeout));
    return reply(name, args);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A vault placeholder (built here so no tool fills it in while writing this file).
String placeholder(String name, String field) => '{{' 'vault:$name.$field}}';

void main() {
  late _FakePhone phone;
  late PhoneTools tools;

  setUp(() {
    phone = _FakePhone();
    tools = PhoneTools(phone: () => phone, settle: Duration.zero);
  });

  test('lists the phone tools the brain needs', () {
    expect(
      [for (final t in tools.tools) t.name],
      containsAll(['phone_screen', 'phone_ui_tree', 'phone_click', 'phone_type', 'phone_key', 'phone_swipe', 'phone_open']),
    );
  });

  test('without a phone it says so and sends nothing', () async {
    final r = await PhoneTools(phone: () => null).call('phone_screen', {});
    expect(r.isError, true);
    expect(r.text, contains('no phone is connected'));

    phone.active = false;
    final r2 = await tools.call('phone_key', {'key': 'home'});
    expect(r2.isError, true);
    expect(phone.calls, isEmpty);
  });

  test('a phone app without phone control asks for the new APK', () async {
    phone.control = null;
    final r = await tools.call('phone_ui_tree', {});
    expect(r.isError, true);
    expect(r.text, contains('APK'));
    expect(phone.calls, isEmpty);
  });

  test('forwards the call to the phone and returns its text', () async {
    phone.reply = (_, _) => {'text': 'tapped [3] Button "Send"'};
    final r = await tools.call('phone_click', {'index': 3});
    expect(r.isError, false);
    expect(r.text, 'tapped [3] Button "Send"');
    expect(phone.calls.single.$1, 'phone_click');
    expect(phone.calls.single.$2, {'index': 3});
  });

  test('the phone\'s errors come back as errors', () async {
    phone.reply = (_, _) => {'text': 'error: Minerva\'s accessibility service is off', 'error': true};
    final r = await tools.call('phone_key', {'key': 'back'});
    expect(r.isError, true);
    expect(r.text, contains('accessibility service is off'));
  });

  test('a screenshot comes back as an image, with time for the capture prompt', () async {
    final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);
    phone.reply = (_, _) => {'text': 'Screenshot of the phone, 576×1280 px.', 'png': base64Encode(png)};
    final r = await tools.call('phone_screen', {});
    expect(r.png, png);
    expect(phone.calls.single.$3, const Duration(seconds: 75));
  });

  test('no answer from the phone is an error', () async {
    phone.reply = (_, _) => null;
    final r = await tools.call('phone_open', {'target': 'WhatsApp'});
    expect(r.isError, true);
    expect(r.text, contains('did not answer'));
  });

  group('phone_type with the vault', () {
    late Directory tmp;
    late Vault vault;

    setUp(() async {
      tmp = Directory.systemTemp.createTempSync('minerva-phone-tools-test');
      vault = await Vault.open('${tmp.path}/vault');
      await vault.save('bank', 'Bank login', const [VaultField('pin', 's3cr3t-pin')]);
      tools = PhoneTools(phone: () => phone, vault: vault, settle: Duration.zero);
    });

    tearDown(() => tmp.deleteSync(recursive: true));

    test('fills placeholders on the desktop and hides the typed length', () async {
      phone.reply = (_, args) => {'text': 'typed ${(args['text'] as String).length} characters into [2] EditText'};
      final r = await tools.call('phone_type', {'text': placeholder('bank', 'pin'), 'index': 2});
      expect(phone.calls.single.$2['text'], 's3cr3t-pin');
      expect(r.text, isNot(contains('10')));
      expect(r.text, contains('vault values'));
    });

    test('an unknown credential is an error and nothing is typed', () async {
      final r = await tools.call('phone_type', {'text': placeholder('nope', 'pin')});
      expect(r.isError, true);
      expect(phone.calls, isEmpty);
    });
  });

  test('isConnected reflects active phone with phone control', () {
    expect(tools.isConnected, isTrue);
    phone.active = false;
    expect(tools.isConnected, isFalse);
    phone.active = true;
    phone.control = null;
    expect(tools.isConnected, isFalse);
    expect(PhoneTools(phone: () => null).isConnected, isFalse);
  });

  test('tree: true strips tree before sending and appends phone_ui_tree', () async {
    phone.reply = (name, args) => switch (name) {
          'phone_click' => {'text': 'tapped [3] Button "Chats"'},
          'phone_ui_tree' => {'text': 'App WhatsApp\n[1] EditText "Message"'},
          _ => {'text': 'ok'},
        };
    final r = await tools.call('phone_click', {'index': 3, 'tree': true});
    expect(r.isError, isFalse);
    expect(r.text, contains('tapped [3] Button "Chats"'));
    expect(r.text, contains('[1] EditText "Message"'));
    expect(phone.calls.first.$1, 'phone_click');
    expect(phone.calls.first.$2.containsKey('tree'), isFalse);
    expect(phone.calls.last.$1, 'phone_ui_tree');
  });

  test('phone_batch executes steps in order, inspects once and stops on error', () async {
    final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47]);
    phone.reply = (name, args) => switch (name) {
          'phone_click' => {'text': 'tapped [2]'},
          'phone_type' => {'text': 'typed hi'},
          'phone_ui_tree' => {'text': 'App WhatsApp\n[9] Button "Sent"'},
          'phone_screen' => {'text': 'Screenshot 576x1280', 'png': base64Encode(png)},
          _ => {'text': 'ok'},
        };
    final ok = await tools.call('phone_batch', {
      'steps': [
        {'action': 'phone_click', 'args': {'index': 2}},
        {'action': 'phone_type', 'args': {'text': 'hi'}},
      ],
      'tree': true,
    });
    expect(ok.isError, isFalse);
    expect(ok.text, contains('tapped [2]'));
    expect(ok.text, contains('typed hi'));
    expect(ok.text, contains('[9] Button "Sent"'));

    phone.calls.clear();
    phone.reply = (name, args) => name == 'phone_click'
        ? {'text': 'error: element gone', 'error': true}
        : {'text': 'typed'};
    final fail = await tools.call('phone_batch', {
      'steps': [
        {'action': 'phone_click', 'args': {'index': 9}},
        {'action': 'phone_type', 'args': {'text': 'never'}},
      ],
    });
    expect(fail.isError, isTrue);
    expect(fail.text, contains('step 1 (phone_click) failed'));
    expect(phone.calls.length, 1);
  });
}
