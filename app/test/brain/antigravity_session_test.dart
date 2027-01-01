import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/brain/antigravity_session.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/fallback.dart';

/// A stand-in for `agy acp`: answers the ACP handshake, and each prompt with what the real one
/// says (an API error comes as the turn's message, and the turn ends as if it went well).
/// `perm <toolCall JSON>` asks permission for that call (as agy 1.5.20 does) and says the option
/// Minerva picked.
const _fakeAgy = r'''#!/usr/bin/env python3
import json, sys

def send(m):
    sys.stdout.write(json.dumps(m) + "\n")
    sys.stdout.flush()

def chunk(text):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1",
          "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})

for line in sys.stdin:
    m = json.loads(line)
    method, id = m.get("method"), m.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": 1, "agentInfo": {"version": "test"}}})
    elif method == "session/fork":
        src = m["params"].get("sessionId")
        if src == "missing":
            send({"jsonrpc": "2.0", "id": id, "error": {"code": -32002, "message": "not found"}})
        else:
            send({"jsonrpc": "2.0", "id": id, "result": {"sessionId": "forked-" + str(src)}})
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": id, "result": {"sessionId": "s1"}})
    elif method == "session/prompt":
        text = m["params"]["prompt"][0]["text"]
        if text.startswith("perm "):
            send({"jsonrpc": "2.0", "id": 900, "method": "session/request_permission", "params": {
                  "sessionId": "s1", "toolCall": json.loads(text[5:]),
                  "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                              {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
            while True:
                r = json.loads(sys.stdin.readline())
                if r.get("id") == 900:
                    break
            chunk(r["result"]["outcome"].get("optionId", "cancelled"))
        elif text == "schema":
            chunk("\n⚠ INVALID_ARGUMENT (code 400): * GenerateContentRequest.tools[0].function_declarations[65]"
                  ".parameters.properties[append].items: missing field.\n")
        elif text == "quota":
            chunk("\n⚠️ RESOURCE_EXHAUSTED (code 429): You have exhausted your capacity on this model.\n")
        else:
            chunk("⚠ Ojo: hoy llueve.")
        send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
    elif id is not None:
        send({"jsonrpc": "2.0", "id": id, "result": {}})
''';

void main() {
  late Directory dir;
  late AntigravitySession session;

  AntigravitySession make({Set<String> builtinTools = AntigravitySession.webTools}) => AntigravitySession(
        model: 'gemini-test',
        systemPrompt: '',
        mcpUrl: 'http://127.0.0.1:1/mcp',
        workDir: '${dir.path}/work',
        executable: '${dir.path}/${Platform.isWindows ? 'agy.cmd' : 'agy'}',
        builtinTools: builtinTools,
        conversationsDir: '${dir.path}/brain',
      );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('minerva-agy-test');
    if (Platform.isWindows) {
      File('${dir.path}/agy.py').writeAsStringSync(_fakeAgy);
      File('${dir.path}/agy.cmd').writeAsStringSync('@echo off\r\npython "%~dp0agy.py" %*\r\n');
    } else {
      final agy = File('${dir.path}/agy')..writeAsStringSync(_fakeAgy);
      Process.runSync('chmod', ['+x', agy.path]);
    }
    session = make();
  });

  tearDown(() async {
    session.dispose();
    for (var attempt = 0; attempt < 30; attempt++) {
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
        break;
      } on FileSystemException {
        if (attempt == 29) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  });

  Future<(TurnDone, String)> turn(String text) async {
    final said = StringBuffer();
    final sub = session.events.listen((e) {
      if (e is TextDelta) said.write(e.text);
    });
    final done = session.events.firstWhere((e) => e is TurnDone);
    await session.send(text);
    final r = await done.timeout(const Duration(seconds: 20)) as TurnDone;
    await sub.cancel();
    return (r, said.toString());
  }

  /// The option Minerva picks when agy asks to run [name] on [path] (as agy 1.5.20 asks for
  /// read_file: the resolved path in locations, the model's in rawInput and args).
  Future<String> permission(String name, String path, {String? location}) async {
    final call = {
      'sessionUpdate': 'tool_call',
      'toolCallId': 'c1',
      'name': name,
      'args': {'Path': path},
      'status': 'pending',
      'kind': 'read',
      'locations': [
        {'path': location ?? path},
      ],
      'rawInput': {'Path': path},
    };
    final (_, said) = await turn('perm ${jsonEncode(call)}');
    return said;
  }

  group('Antigravity\'s own tools', () {
    late String media;
    late String photo;

    setUp(() {
      media = '${dir.path}/brain/s1/.system_generated/steps/12/media_0.jpg';
      File(media)
        ..createSync(recursive: true)
        ..writeAsBytesSync([0xff, 0xd8, 0xff]);
      photo = '${dir.path}/photo.jpg';
      File(photo).writeAsBytesSync([0xff, 0xd8, 0xff]);
    });

    test('the brain may read_file the images agy offloaded in its own conversation, nothing else', () async {
      expect(await permission('read_file', media), 'allow');
      expect(await permission('read_file', Uri.file(media).toString()), 'allow');
      expect(await permission('read_file', photo), 'deny');
      expect(await permission('read_file', '${dir.path}/brain/s1/../../photo.jpg'), 'deny');
      expect(await permission('read_file', '${dir.path}/brain/s1/missing.jpg'), 'deny');
      expect(await permission('read_file', media, location: photo), 'deny');
      expect(await permission('read_file', '${dir.path}/brain/s2'), 'deny');
    });

    test('a link in the conversation\'s folder to a file outside it is refused', () async {
      final link = '${dir.path}/brain/s1/link.jpg';
      try {
        Link(link).createSync(photo);
      } on FileSystemException catch (e) {
        if (Platform.isWindows && e.osError?.errorCode == 1314) {
          markTestSkipped('symlinks require privilege on Windows');
          return;
        }
        rethrow;
      }
      expect(await permission('read_file', link), 'deny');
    });

    test('the brain gets Minerva\'s tools and the web, not the shell or file edits', () async {
      expect(await permission('mcp_minerva_camera', ''), 'allow');
      expect(await permission('search_web', ''), 'allow');
      expect(await permission('run_command', media), 'deny');
      expect(await permission('write_file', media), 'deny');
    });

    test('workers read any file with read_file', () async {
      session.dispose();
      session = make(builtinTools: AntigravitySession.fileTools);
      expect(await permission('read_file', photo), 'allow');
      expect(await permission('edit_file', photo), 'deny');
    });

    test('the prompt tells the model how to see an offloaded image', () {
      final brain = AntigravitySession.toolsSection(AntigravitySession.webTools);
      expect(brain, contains("read_file (only for this conversation's own files, below) are allowed"));
      expect(brain, contains('[Resource offloaded to file:///…/media_0.jpg]'));
      expect(brain, contains('call read_file with that file\'s absolute path'));
      expect(brain, contains('open it with mcp_minerva_read_file first, then read_file its offloaded copy'));
      final worker = AntigravitySession.toolsSection(AntigravitySession.fileTools);
      expect(worker, isNot(contains('only for this conversation')));
      expect(worker, contains('read_file shows any other image on the ${HostPlatform.deviceLabel()} too'));
      expect(AntigravitySession.toolsSection(AntigravitySession.fileTools, os: HostOs.linux), contains('on the Linux PC too'));
      expect(AntigravitySession.toolsSection(AntigravitySession.webTools, os: HostOs.windows), contains('on the Windows PC, open it'));
    });
  });

  test('an API error that Antigravity sends as the message ends the turn with an error, unspoken', () async {
    final (done, said) = await turn('schema');
    expect(said, isEmpty);
    expect(done.result, isEmpty);
    expect(done.error, contains('INVALID_ARGUMENT (code 400)'));
    expect(done.error, contains('items: missing field'));
    expect(done.limit, isNull);
  });

  test('a quota error from Antigravity is a usage limit, so the fallback takes over', () async {
    final (done, said) = await turn('quota');
    expect(said, isEmpty);
    expect(done.error, contains('RESOURCE_EXHAUSTED'));
    expect(done.limit?.reason, LimitReason.usage);
  });

  test('the model\'s own text with a warning sign is still its answer', () async {
    final (done, said) = await turn('hola');
    expect(said, '⚠ Ojo: hoy llueve.');
    expect(done.error, isNull);
    expect(done.result, '⚠ Ojo: hoy llueve.');
  });

  test('apiError reads only the API error line', () {
    expect(AntigravitySession.apiError('\n⚠ UNAVAILABLE (code 503): The model is overloaded.\n'),
        'UNAVAILABLE (code 503): The model is overloaded.');
    expect(AntigravitySession.apiError('⚠ Cuidado con el código 400.'), isNull);
    expect(AntigravitySession.apiError('Hola'), isNull);
  });

  test('session/fork branches an existing conversation and falls back to session/new when missing', () async {
    String? assigned;
    final forked = AntigravitySession(
      model: 'gemini-test',
      systemPrompt: '',
      mcpUrl: 'http://127.0.0.1:1/mcp',
      workDir: '${dir.path}/work',
      executable: '${dir.path}/${Platform.isWindows ? 'agy.cmd' : 'agy'}',
      forkFromSessionId: 'orig-42',
      onSessionId: (id) => assigned = id,
      conversationsDir: '${dir.path}/brain',
    );
    addTearDown(forked.dispose);
    await forked.start();
    expect(forked.sessionId, 'forked-orig-42');
    expect(forked.currentSessionId, 'forked-orig-42');
    expect(forked.forkFromSessionId, isNull);
    expect(assigned, 'forked-orig-42');
    forked.disableCrashRetry();
    expect(forked.allowCrashRetry, isFalse);

    String? fallbackAssigned;
    final fallback = AntigravitySession(
      model: 'gemini-test',
      systemPrompt: '',
      mcpUrl: 'http://127.0.0.1:1/mcp',
      workDir: '${dir.path}/work',
      executable: '${dir.path}/${Platform.isWindows ? 'agy.cmd' : 'agy'}',
      forkFromSessionId: 'missing',
      onSessionId: (id) => fallbackAssigned = id,
      conversationsDir: '${dir.path}/brain',
    );
    addTearDown(fallback.dispose);
    await fallback.start();
    expect(fallback.sessionId, 's1');
    expect(fallbackAssigned, 's1');
  });

}
