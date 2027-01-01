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
import json, queue, sys, threading

out_lock = threading.Lock()
inbox = queue.Queue()

def send(m):
    with out_lock:
        sys.stdout.write(json.dumps(m) + "\n")
        sys.stdout.flush()

def chunk(text):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1",
          "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})

def tool_call(call_id, name, raw_input):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1",
          "update": {"sessionUpdate": "tool_call", "toolCallId": call_id, "name": name,
                     "status": "in_progress", "rawInput": raw_input}}})

def ask_perm(perm_id, call):
    send({"jsonrpc": "2.0", "id": perm_id, "method": "session/request_permission", "params": {
          "sessionId": "s1", "toolCall": call,
          "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                      {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
    while True:
        r = inbox.get()
        if r is None:
            return "cancelled"
        if r.get("id") == perm_id:
            return r["result"]["outcome"].get("optionId", "cancelled")

def reader():
    for line in sys.stdin:
        try:
            inbox.put(json.loads(line))
        except Exception:
            continue
    inbox.put(None)

threading.Thread(target=reader, daemon=True).start()

mode = None
attempts = 0
perm_seq = 900

while True:
    m = inbox.get()
    if m is None:
        break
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
        if mode == "refuse_cancel_end_turn":
            mode = None
            chunk("recovered: " + text)
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
        elif mode == "refuse_cancel_stopped":
            mode = None
            chunk("recovered_cancelled: " + text)
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
        elif mode == "refuse_loop":
            attempts += 1
            perm_seq += 1
            call = {"sessionUpdate": "tool_call", "toolCallId": f"loop-{attempts}", "name": "edit_file",
                    "args": {"Path": "/tmp/nope.txt"}, "status": "pending", "kind": "edit",
                    "locations": [{"path": "/tmp/nope.txt"}], "rawInput": {"Path": "/tmp/nope.txt"}}
            tool_call(f"loop-{attempts}", "edit_file", {"Path": "/tmp/nope.txt"})
            ask_perm(perm_seq, call)
            sys.stderr.write(f"LOOP_ATTEMPTS={attempts}\n")
            sys.stderr.flush()
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
        elif mode == "refuse_hold":
            mode = None
            sys.stderr.write("HOLD_ENTERED\n")
            sys.stderr.flush()
            while True:
                ev = inbox.get()
                if ev is None:
                    send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "cancelled"}})
                    break
                if ev.get("method") == "session/cancel":
                    send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "cancelled"}})
                    break
                if ev.get("method") == "session/prompt":
                    steer_text = ev["params"]["prompt"][0]["text"]
                    send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
                    chunk("steered: " + steer_text)
                    send({"jsonrpc": "2.0", "id": ev.get("id"), "result": {"stopReason": "end_turn"}})
                    break
        elif text in ("refuse_cancel_end_turn", "refuse_cancel_stopped", "refuse_loop", "refuse_hold"):
            chunk("preamble before refused call ")
            call = {"sessionUpdate": "tool_call", "toolCallId": "e1", "name": "edit_file",
                    "args": {"Path": "/tmp/nope.txt"}, "status": "pending", "kind": "edit",
                    "locations": [{"path": "/tmp/nope.txt"}], "rawInput": {"Path": "/tmp/nope.txt"}}
            tool_call("e1", "edit_file", {"Path": "/tmp/nope.txt"})
            perm_seq += 1
            picked = ask_perm(perm_seq, call)
            if text == "refuse_loop":
                attempts = 1
                sys.stderr.write(f"LOOP_ATTEMPTS={attempts}\n")
                sys.stderr.flush()
            mode = text
            stop_reason = "cancelled" if text == "refuse_cancel_stopped" else "end_turn"
            # Mimic agy 1.6.7: reject_once cancels the cascade without emitting text.
            if picked != "deny":
                chunk("unexpected-" + picked)
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": stop_reason}})
        elif text.startswith("perm "):
            perm_seq += 1
            picked = ask_perm(perm_seq, json.loads(text[5:]))
            chunk(picked)
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
        elif text == "schema":
            chunk("\n⚠ INVALID_ARGUMENT (code 400): * GenerateContentRequest.tools[0].function_declarations[65]"
                  ".parameters.properties[append].items: missing field.\n")
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
        elif text == "quota":
            chunk("\n⚠️ RESOURCE_EXHAUSTED (code 429): You have exhausted your capacity on this model.\n")
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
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

  Future<void> waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 10)}) async {
    final deadline = DateTime.now().add(timeout);
    while (!cond()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out waiting for condition');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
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

    test('the prompt tells the model how to see an offloaded image and never to use native edits/shell', () {
      final brain = AntigravitySession.toolsSection(AntigravitySession.webTools);
      expect(brain, contains("read_file (only for this conversation's own files, below) are allowed"));
      expect(brain, contains('[Resource offloaded to file:///…/media_0.jpg]'));
      expect(brain, contains('call read_file with that file\'s absolute path'));
      expect(brain, contains('open it with mcp_minerva_read_file first, then read_file its offloaded copy'));
      expect(brain, contains('edit_file'));
      expect(brain, contains('write_file'));
      expect(brain, contains('run_command'));
      expect(brain, contains('mcp_minerva_write_file'));
      expect(brain, contains('mcp_minerva_run_command'));
      expect(brain, contains('exit_plan_mode'));
      final worker = AntigravitySession.toolsSection(AntigravitySession.fileTools);
      expect(worker, isNot(contains('only for this conversation')));
      expect(worker, contains('read_file shows any other image on the ${HostPlatform.deviceLabel()} too'));
      expect(AntigravitySession.toolsSection(AntigravitySession.fileTools, os: HostOs.linux), contains('on the Linux PC too'));
      expect(AntigravitySession.toolsSection(AntigravitySession.webTools, os: HostOs.windows), contains('on the Windows PC, open it'));
    });
  });

  group('Refused native tool recovery', () {
    test('auto-resumes once after reject_once cancels turn with end_turn or cancelled', () async {
      final (endTurnDone, _) = await turn('refuse_cancel_end_turn');
      expect(endTurnDone.interrupted, isFalse);
      expect(endTurnDone.error, isNull);
      expect(endTurnDone.result, startsWith('recovered: '));
      expect(endTurnDone.result, contains('edit_file'));
      expect(endTurnDone.result, contains('mcp_minerva_write_file'));
      expect(endTurnDone.result, contains('mcp_minerva_run_command'));

      final (cancelledDone, _) = await turn('refuse_cancel_stopped');
      expect(cancelledDone.interrupted, isFalse);
      expect(cancelledDone.error, isNull);
      expect(cancelledDone.result, startsWith('recovered_cancelled: '));
      expect(cancelledDone.result, contains('edit_file'));
      expect(cancelledDone.result, contains('mcp_minerva_write_file'));
      expect(cancelledDone.result, contains('mcp_minerva_run_command'));
    });

    test('stops retrying after 2 automatic retries (3 prompts total) and emits a clear error', () async {
      final (done, _) = await turn('refuse_loop');
      expect(done.interrupted, isFalse);
      expect(done.error, isNotNull);
      expect(done.error, contains('edit_file'));
      expect(done.error, contains('mcp_minerva_write_file'));
      expect(done.error, contains('mcp_minerva_run_command'));
      await waitUntil(() => session.stderrTail.contains('LOOP_ATTEMPTS=3'));
      expect(session.stderrTail, isNot(contains('LOOP_ATTEMPTS=4')));
    });

    test('explicit interrupt during refused-tool recovery ends interrupted without more retries', () async {
      final doneFuture = session.events.firstWhere((e) => e is TurnDone).timeout(const Duration(seconds: 10));
      await session.send('refuse_hold');
      await waitUntil(() => session.stderrTail.contains('HOLD_ENTERED'));
      session.interrupt();
      final done = await doneFuture as TurnDone;
      expect(done.interrupted, isTrue);
      expect(done.error, isNull);
    });

    test('a new message sent during refused-tool recovery steers cleanly to the new turn', () async {
      final doneFuture = session.events.firstWhere((e) => e is TurnDone).timeout(const Duration(seconds: 10));
      await session.send('refuse_hold');
      await waitUntil(() => session.stderrTail.contains('HOLD_ENTERED'));
      await session.send('new instruction');
      final done = await doneFuture as TurnDone;
      expect(done.interrupted, isFalse);
      expect(done.error, isNull);
      expect(done.result, 'steered: new instruction');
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
