import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/antigravity_session.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/fallback.dart';

/// A stand-in for `agy acp`: answers the ACP handshake, and each prompt with what the real one
/// says (an API error comes as the turn's message, and the turn ends as if it went well).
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
    elif method == "session/new":
        send({"jsonrpc": "2.0", "id": id, "result": {"sessionId": "s1"}})
    elif method == "session/prompt":
        text = m["params"]["prompt"][0]["text"]
        if text == "schema":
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

  setUp(() {
    dir = Directory.systemTemp.createTempSync('minerva-agy-test');
    final agy = File('${dir.path}/agy')..writeAsStringSync(_fakeAgy);
    Process.runSync('chmod', ['+x', agy.path]);
    session = AntigravitySession(
      model: 'gemini-test',
      systemPrompt: '',
      mcpUrl: 'http://127.0.0.1:1/mcp',
      workDir: '${dir.path}/work',
      executable: agy.path,
    );
  });

  tearDown(() {
    session.dispose();
    dir.deleteSync(recursive: true);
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
}
