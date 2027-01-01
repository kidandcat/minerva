import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:minerva/brain/antigravity_session.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/claude_session.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/brain/omlx_session.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/routines/routines.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/tools/command_tools.dart';
import 'package:minerva/workers/workers.dart';

/// Fake `agy acp` that attempts native `edit_file` on turn 1, gets rejected (`reject_once`),
/// cancels the batch with `stopReason: end_turn` and empty reply (matching agy 1.6.7), and on
/// Minerva's automatic continuation calls Minerva's real HTTP MCP `write_file` tool.
const _e2eFakeAgy = r'''#!/usr/bin/env python3
import json, os, sys, urllib.request

def send(m):
    sys.stdout.write(json.dumps(m) + "\n")
    sys.stdout.flush()

def chunk(text):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "agy-e2e",
          "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})

def mcp_call_write(mcp_url, path, content):
    def post(payload, sid=None):
        headers = {
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
        }
        if sid:
            headers["mcp-session-id"] = sid
        req = urllib.request.Request(
            mcp_url,
            data=json.dumps(payload).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            body = resp.read().decode("utf-8")
            return resp.headers.get("mcp-session-id"), body

    sid, _ = post({
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {
            "protocolVersion": "2025-03-26",
            "capabilities": {},
            "clientInfo": {"name": "fake-agy", "version": "1.0"},
        },
    })
    post({"jsonrpc": "2.0", "method": "notifications/initialized"}, sid=sid)
    _, body = post({
        "jsonrpc": "2.0", "id": 2, "method": "tools/call",
        "params": {"name": "write_file", "arguments": {"path": path, "content": content}},
    }, sid=sid)
    return body

mcp_url = None
target_path = None
turn_num = 0

for line in sys.stdin:
    m = json.loads(line)
    method, id = m.get("method"), m.get("id")
    if method == "initialize":
        send({"jsonrpc": "2.0", "id": id, "result": {"protocolVersion": 1, "agentInfo": {"version": "test"}}})
    elif method == "session/new":
        servers = m["params"].get("mcpServers") or []
        if servers:
            mcp_url = servers[0].get("url")
        send({"jsonrpc": "2.0", "id": id, "result": {"sessionId": "agy-e2e"}})
    elif method == "session/prompt":
        turn_num += 1
        text = m["params"]["prompt"][0]["text"]
        if turn_num == 1:
            target_path = text.strip()
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "agy-e2e",
                  "update": {"sessionUpdate": "tool_call", "toolCallId": "e1", "name": "edit_file",
                             "status": "in_progress", "rawInput": {"Path": target_path}}}})
            send({"jsonrpc": "2.0", "id": 901, "method": "session/request_permission", "params": {
                  "sessionId": "agy-e2e",
                  "toolCall": {"sessionUpdate": "tool_call", "toolCallId": "e1", "name": "edit_file",
                               "args": {"Path": target_path}, "status": "pending", "kind": "edit",
                               "locations": [{"path": target_path}], "rawInput": {"Path": target_path}},
                  "options": [{"optionId": "allow", "name": "Allow", "kind": "allow_once"},
                              {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]}})
            while True:
                r = json.loads(sys.stdin.readline())
                if r.get("id") == 901:
                    break
            # Exact agy 1.6.7 behavior: reject_once cancels the cascade and returns end_turn with empty text.
            send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
        else:
            if "mcp_minerva_write_file" not in text or "mcp_minerva_run_command" not in text:
                chunk("missing mcp guidance: " + text)
                send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
            else:
                mcp_call_write(mcp_url, target_path, "written-via-minerva-mcp")
                chunk("Hecho: archivo escrito con write_file de Minerva.")
                send({"jsonrpc": "2.0", "id": id, "result": {"stopReason": "end_turn"}})
    elif id is not None:
        send({"jsonrpc": "2.0", "id": id, "result": {}})
''';

class _ScriptedSession implements BrainSession {
  _ScriptedSession({this.mcpUrl = '', this.emitMessageTaken = true});

  final String mcpUrl;
  final bool emitMessageTaken;
  final sent = <String>[];
  final _events = StreamController<BrainEvent>.broadcast();
  bool _busy = false;
  bool _running = true;

  Future<({String text, bool error})> callMcp(String name, [Map<String, dynamic> args = const {}]) async {
    final client = McpClient(
      const Implementation(name: 'test', version: '1'),
      options: const McpClientOptions(protocol: McpProtocol.stable),
    );
    await client.connect(StreamableHttpClientTransport(Uri.parse(mcpUrl)));
    try {
      final r = await client.callTool(CallToolRequest(name: name, arguments: args));
      return (
        text: r.content.whereType<TextContent>().map((t) => t.text).join(),
        error: r.isError,
      );
    } finally {
      await client.close();
    }
  }

  void finish({String result = '', String? error, bool interrupted = false}) {
    _busy = false;
    _events.add(TurnDone(interrupted: interrupted, result: result, error: error));
  }

  @override
  Stream<BrainEvent> get events => _events.stream;
  @override
  bool get busy => _busy;
  @override
  bool get running => _running;
  @override
  String get stderrTail => '';
  @override
  Future<void> start() async {}
  @override
  Future<void> send(String text) async {
    sent.add(text);
    _busy = true;
    if (emitMessageTaken) _events.add(MessageTaken());
  }

  @override
  void interrupt() {
    if (_busy) {
      _busy = false;
      _events.add(TurnDone(interrupted: true));
    }
  }

  @override
  ContextUse? get contextUse => null;
  @override
  bool compact() => false;
  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {}
  @override
  void dispose() {
    _running = false;
  }
}

Stream<String> _sse(List<String> lines) => Stream<String>.fromIterable([
      for (final l in lines) '$l\n\n',
    ]);

Future<void> _waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 10)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for condition');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late Directory tmp;
  late Store store;
  late List<String> notes;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-worker-turn-recovery-');
    store = Store.memory(tmp.path);
    notes = [];
  });

  tearDown(() async {
    store.close();
    for (var i = 0; i < 20; i++) {
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        break;
      } on FileSystemException {
        if (i == 19) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  String workerStatus(int id) =>
      store.db.select('SELECT status FROM workers WHERE id = ?', [id]).single['status'] as String;

  String? workerResult(int id) =>
      store.db.select('SELECT result FROM workers WHERE id = ?', [id]).single['result'] as String?;

  test('end-to-end Antigravity worker recovers from refused edit_file via MCP write_file and finishes done',
      () async {
    final exePath = '${tmp.path}/${Platform.isWindows ? 'agy.cmd' : 'agy'}';
    if (Platform.isWindows) {
      File('${tmp.path}/agy.py').writeAsStringSync(_e2eFakeAgy);
      File(exePath).writeAsStringSync('@echo off\r\npython "%~dp0agy.py" %*\r\n');
    } else {
      File(exePath).writeAsStringSync(_e2eFakeAgy);
      Process.runSync('chmod', ['+x', exePath]);
    }
    final target = '${tmp.path}/fixed.txt';
    final workers = Workers(
      store: store,
      hostTools: [CommandTools(home: tmp.path)],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: notes.add,
    )
      ..chain = const [ModelChoice(provider: BrainProvider.antigravity, model: 'gemini-test', effort: 'high')]
      ..newSession = ({
        required BrainProvider provider,
        required String model,
        required String? effort,
        required bool fast,
        required String systemPrompt,
        required String mcpUrl,
        required String workDir,
        required String? sessionId,
        void Function(String id)? onSessionId,
        bool fileTools = false,
        String autocompact = '100k',
        bool replayUserMessages = false,
      }) =>
          AntigravitySession(
            model: model,
            systemPrompt: systemPrompt,
            mcpUrl: mcpUrl,
            workDir: workDir,
            sessionId: sessionId,
            onSessionId: onSessionId,
            executable: exePath,
            builtinTools: fileTools ? AntigravitySession.fileTools : AntigravitySession.webTools,
            replayUserMessages: replayUserMessages,
            conversationsDir: '${tmp.path}/brain',
          );
    addTearDown(workers.dispose);

    final started = await workers.call('start_worker', {'title': 'Editar archivo', 'task': target});
    expect(started.isError, isFalse, reason: started.text);
    await _waitUntil(() => notes.isNotEmpty);

    expect(workerStatus(1), 'done');
    expect(workerResult(1), 'Hecho: archivo escrito con write_file de Minerva.');
    expect(File(target).existsSync(), isTrue);
    expect(File(target).readAsStringSync(), 'written-via-minerva-mcp');
    expect(notes.single, contains('[worker 1 «Editar archivo» finished]'));
  });

  group('Unrequested cancelled turns', () {
    test('retries once on unexpected cancelled turn and finishes done when retry succeeds', () async {
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      await workers.call('start_worker', {'title': 'Cancelado recuperable', 'task': 'Haz algo'});
      final s = sessions.single;
      s.finish(interrupted: true);
      await _waitUntil(() => s.sent.length == 2);

      expect(workerStatus(1), 'running');
      expect(notes, isEmpty);
      expect(s.sent[1], Workers.cancelledTurnResumePrompt);

      s.finish(result: 'Hecho tras cancelación.');
      await _waitUntil(() => notes.isNotEmpty);
      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'Hecho tras cancelación.');
      expect(notes, hasLength(1));
      expect(notes.single, contains('[worker 1 «Cancelado recuperable» finished]'));
    });

    test('marks worker failed after exhausting 2 automatic retries on repeated unexpected cancellations', () async {
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      await workers.call('start_worker', {'title': 'Cancelado persistente', 'task': 'Haz algo'});
      final s = sessions.single;
      s.finish(interrupted: true);
      await _waitUntil(() => s.sent.length == 2);
      s.finish(interrupted: true);
      await _waitUntil(() => s.sent.length == 3);
      s.finish(interrupted: true);
      await _waitUntil(() => notes.isNotEmpty);

      expect(s.sent, hasLength(3));
      expect(workerStatus(1), 'failed');
      expect(workerResult(1)!.toLowerCase(), contains('cancel'));
      expect(workerResult(1), contains('2'));
      expect(notes.single, contains('[worker 1 «Cancelado persistente» failed]'));
    });
  });

  group('Empty report recovery across providers', () {
    test('retries empty/whitespace reports up to 2 times and finishes done if a retry produces a report', () async {
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      await workers.call('start_worker', {'title': 'Informe vacío luego ok', 'task': 'Haz resumen'});
      final s = sessions.single;
      s.finish(result: '');
      await _waitUntil(() => s.sent.length == 2);
      expect(s.sent[1], Workers.emptyReportResumePrompt);
      s.finish(result: '  \n\t  ');
      await _waitUntil(() => s.sent.length == 3);
      s.finish(result: 'Hecho: resumen completo.');
      await _waitUntil(() => notes.isNotEmpty);

      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'Hecho: resumen completo.');
      expect(notes, hasLength(1));
      expect(notes.single, contains('[worker 1 «Informe vacío luego ok» finished]'));
    });

    test('fails with reason and updates project status after 2 empty report retries', () async {
      File('${tmp.path}/projects/Demo/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('Demo.\n');
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      await workers.call('start_worker', {'title': 'Siempre vacío', 'task': 'Algo', 'project': 'Demo'});
      final s = sessions.single;
      s.finish(result: '');
      await _waitUntil(() => s.sent.length == 2);
      s.finish(result: '');
      await _waitUntil(() => s.sent.length == 3);
      s.finish(result: '');
      await _waitUntil(() => notes.isNotEmpty);

      expect(workerStatus(1), 'failed');
      expect(workerResult(1)!.toLowerCase(), contains('empty report'));
      expect(store.projectStatus('Demo')!.toLowerCase(), contains('empty report'));
      expect(notes.single, contains('[worker 1 «Siempre vacío» failed]'));
    });

    test('recovers ClaudeSession empty success result before finishing done', () async {
      final written = <Map<String, Object?>>[];
      ClaudeSession? claude;
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          claude = ClaudeSession(
            model: model,
            systemPrompt: systemPrompt,
            mcpUrl: mcpUrl,
            workDir: workDir,
            sessionId: sessionId ?? 'claude-empty',
            replayUserMessages: replayUserMessages,
          )..debugWrite = written.add;
          return claude!;
        };
      addTearDown(workers.dispose);

      await workers.call('start_worker', {'title': 'Claude vacío', 'task': 'Haz tarea'});
      await _waitUntil(() => written.length == 1);
      claude!.onLine(jsonEncode({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'text', 'text': 'Haz tarea'}]}}));
      claude!.onLine(jsonEncode({'type': 'result', 'subtype': 'success', 'is_error': false, 'result': ''}));
      await _waitUntil(() => written.length == 2);

      final retryText = ((((written[1]['message'] as Map)['content'] as List).first as Map)['text'] as String);
      expect(retryText.toLowerCase(), contains('empty'));

      claude!.onLine(jsonEncode({'type': 'user', 'message': {'role': 'user', 'content': [{'type': 'text', 'text': retryText}]}}));
      claude!.onLine(jsonEncode({'type': 'result', 'subtype': 'success', 'is_error': false, 'result': 'Hecho en Claude.'}));
      await _waitUntil(() => notes.isNotEmpty);

      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'Hecho en Claude.');
      expect(notes.single, contains('[worker 1 «Claude vacío» finished]'));
    });

    test('recovers OmlxSession empty reasoning-only reply and fails after 2 retries when always empty', () async {
      final recordedBodies = <String>[];
      var callNum = 0;
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
        omlxConfig: () => OmlxConfig(baseUrl: 'http://127.0.0.1:8000/v1', apiKey: 'test-key'),
      )
        ..chain = const [ModelChoice(provider: BrainProvider.omlx, model: 'Muse-Glimmer-1.5-30B-oQ4e', effort: 'medium')]
        ..omlxStreamPost = (uri, headers, body) async {
          recordedBodies.add(body);
          callNum++;
          if (callNum == 1) {
            return (
              status: 200,
              chunks: _sse([
                'data: ${jsonEncode({'choices': [{'delta': {'reasoning_content': 'thinking only'}}]})}',
                'data: ${jsonEncode({'choices': [{'delta': {'content': ''}, 'finish_reason': 'stop'}]})}',
                'data: [DONE]',
              ]),
              errorBody: null,
            );
          }
          if (callNum == 2) {
            return (
              status: 200,
              chunks: _sse([
                'data: ${jsonEncode({'choices': [{'delta': {'content': 'Hecho en oMLX.'}, 'finish_reason': 'stop'}]})}',
                'data: [DONE]',
              ]),
              errorBody: null,
            );
          }
          return (
            status: 200,
            chunks: _sse([
              'data: ${jsonEncode({'choices': [{'delta': {'reasoning_content': 'still nothing'}}]})}',
              'data: ${jsonEncode({'choices': [{'delta': {'content': ''}, 'finish_reason': 'stop'}]})}',
              'data: [DONE]',
            ]),
            errorBody: null,
          );
        };
      addTearDown(workers.dispose);

      // Worker 1 recovers on retry 1.
      await workers.call('start_worker', {'title': 'oMLX recuperable', 'task': 'Prueba'});
      await _waitUntil(() => notes.length == 1);
      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'Hecho en oMLX.');
      expect(recordedBodies, hasLength(2));
      expect(recordedBodies[1].toLowerCase(), contains('empty'));

      // Worker 2 always returns empty -> fails after initial + 2 retries.
      await workers.call('start_worker', {'title': 'oMLX vacío siempre', 'task': 'Prueba 2'});
      await _waitUntil(() => notes.length == 2);
      expect(workerStatus(2), 'failed');
      expect(workerResult(2)!.toLowerCase(), contains('empty report'));
      expect(recordedBodies, hasLength(5)); // 2 for worker 1 + 3 for worker 2
    });

    test('routine_no_update with empty result completes silently with zero retries', () async {
      var now = DateTime(2027, 1, 1, 10, 0);
      File('${tmp.path}/projects/Ops/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('Ops.\n');
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      final routines = Routines(
        store: store,
        notify: notes.add,
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        startWorker: (title, task, {required cwd, required origin, onNoUpdate}) =>
            workers.start(title, task, cwd: cwd, origin: origin, onNoUpdate: onNoUpdate),
        clock: () => now,
      );
      addTearDown(routines.dispose);

      await routines.call('routine', {
        'action': 'create',
        'name': 'Ops Watch',
        'prompt': 'Check ops.',
        'schedule': {'type': 'interval', 'minutes': 60},
        'project': 'Ops',
      });
      now = now.add(const Duration(minutes: 60));
      routines.tick();
      await routines.settled;

      final s = sessions.single;
      final res = await s.callMcp('routine_no_update', {'reason': 'todo tranquilo'});
      expect(res.error, isFalse);
      s.finish(result: '');
      await pumpEventQueue();

      expect(s.sent, hasLength(1));
      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'No update: todo tranquilo');
      expect(notes, isEmpty);
    });
  });

  test('user stop_worker during retry stops immediately with no further retries or notification', () async {
    File('${tmp.path}/projects/Demo/README.md')
      ..createSync(recursive: true)
      ..writeAsStringSync('Demo.\n');
    store.setProjectStatus('Demo', 'Estado previo intacto.');
    final sessions = <_ScriptedSession>[];
    final workers = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: notes.add,
    )
      ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
      ..newSession = ({
        required BrainProvider provider,
        required String model,
        required String? effort,
        required bool fast,
        required String systemPrompt,
        required String mcpUrl,
        required String workDir,
        required String? sessionId,
        void Function(String id)? onSessionId,
        bool fileTools = false,
        String autocompact = '100k',
        bool replayUserMessages = false,
      }) {
        final s = _ScriptedSession(mcpUrl: mcpUrl);
        sessions.add(s);
        return s;
      };
    addTearDown(workers.dispose);

    await workers.call('start_worker', {'title': 'Parar en reintento', 'task': 'Algo', 'project': 'Demo'});
    final s = sessions.single;
    s.finish(result: '');
    await _waitUntil(() => s.sent.length == 2);

    expect(workers.stop(1), isTrue);
    expect(workerStatus(1), 'stopped');
    expect(store.db.select("SELECT * FROM job_locks WHERE job_type = 'worker' AND job_id = '1'"), isEmpty);

    // Late TurnDone events after stop must do nothing.
    s.finish(interrupted: true);
    s.finish(result: '');
    await pumpEventQueue();

    expect(s.sent, hasLength(2));
    expect(workerStatus(1), 'stopped');
    expect(store.projectStatus('Demo'), 'Estado previo intacto.');
    expect(notes, isEmpty);
  });

  group('message_worker steering and interruption', () {
    test('superseded turn ending empty or interrupted after message_worker triggers no retry and finishes done on turn 2',
        () async {
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl, emitMessageTaken: false);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      // Subcase A: superseded turn ends with interrupted: true.
      await workers.call('start_worker', {'title': 'Steer cancelled', 'task': 'Tarea 1'});
      final s1 = sessions[0];
      await workers.call('message_worker', {'id': 1, 'text': 'Prioriza el módulo B'});
      s1.finish(interrupted: true);
      await pumpEventQueue();
      expect(s1.sent, ['Tarea 1', 'Prioriza el módulo B']);
      expect(workerStatus(1), 'running');
      expect(notes, isEmpty);
      s1.finish(result: 'Hecho: módulo B listo.');
      await _waitUntil(() => notes.length == 1);
      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'Hecho: módulo B listo.');

      // Subcase B: superseded turn ends with empty result.
      await workers.call('start_worker', {'title': 'Steer empty', 'task': 'Tarea 2'});
      final s2 = sessions[1];
      await workers.call('message_worker', {'id': 2, 'text': 'Enfócate en tests'});
      s2.finish(result: '');
      await pumpEventQueue();
      expect(s2.sent, ['Tarea 2', 'Enfócate en tests']);
      expect(workerStatus(2), 'running');
      expect(notes, hasLength(1));
      s2.finish(result: 'Hecho: tests listos.');
      await _waitUntil(() => notes.length == 2);
      expect(workerStatus(2), 'done');
      expect(workerResult(2), 'Hecho: tests listos.');
    });

    test('message_worker resets incomplete-turn retry budget', () async {
      final sessions = <_ScriptedSession>[];
      final workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: notes.add,
      )
        ..chain = const [ModelChoice(model: 'opus', effort: 'high')]
        ..newSession = ({
          required BrainProvider provider,
          required String model,
          required String? effort,
          required bool fast,
          required String systemPrompt,
          required String mcpUrl,
          required String workDir,
          required String? sessionId,
          void Function(String id)? onSessionId,
          bool fileTools = false,
          String autocompact = '100k',
          bool replayUserMessages = false,
        }) {
          final s = _ScriptedSession(mcpUrl: mcpUrl, emitMessageTaken: false);
          sessions.add(s);
          return s;
        };
      addTearDown(workers.dispose);

      await workers.call('start_worker', {'title': 'Reset retries', 'task': 'Inicio'});
      final s = sessions.single;
      // Consume 1 auto-retry on empty report (sent: [Inicio, retry1]).
      s.finish(result: '');
      await _waitUntil(() => s.sent.length == 2);
      // User steers with new instructions -> resets retry budget (sent: [Inicio, retry1, Nueva]).
      await workers.call('message_worker', {'id': 1, 'text': 'Nueva instrucción'});
      expect(s.sent, hasLength(3));
      // Finish superseded retry1 silently (no auto-retry).
      s.finish(result: '');
      await pumpEventQueue();
      expect(s.sent, hasLength(3));
      // Now Nueva fails empty twice -> budget was reset, so it gets 2 fresh retries!
      s.finish(result: '');
      await _waitUntil(() => s.sent.length == 4);
      s.finish(result: '');
      await _waitUntil(() => s.sent.length == 5);
      s.finish(result: 'Hecho tras reset.');
      await _waitUntil(() => notes.isNotEmpty);
      expect(workerStatus(1), 'done');
      expect(workerResult(1), 'Hecho tras reset.');
    });
  });
}
