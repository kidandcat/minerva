import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:minerva/app/assistant.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/tools/tool_provider.dart';
import 'package:minerva/voice/voice_levels.dart';
import 'package:minerva/workers/workers.dart';

/// A worker's agent that runs nothing: the test plays its part (tool calls, turn ends).
class _FakeSession implements BrainSession {
  _FakeSession(this.provider, this.model, this.systemPrompt, this.mcpUrl);

  final BrainProvider provider;
  final String model;
  final String systemPrompt;
  final String mcpUrl;
  final sent = <String>[];
  final _events = StreamController<BrainEvent>.broadcast();

  Future<T> _client<T>(Future<T> Function(McpClient c) use) async {
    final client = McpClient(
      const Implementation(name: 'test', version: '1'),
      options: const McpClientOptions(protocol: McpProtocol.stable),
    );
    await client.connect(StreamableHttpClientTransport(Uri.parse(mcpUrl)));
    try {
      return await use(client);
    } finally {
      await client.close();
    }
  }

  /// Calls [name] on the worker's MCP server, as the agent would.
  Future<String> call(String name, [Map<String, dynamic> args = const {}]) => _client((c) async {
        final r = await c.callTool(CallToolRequest(name: name, arguments: args));
        return (r.content.first as TextContent).text;
      });

  /// The tools the worker's MCP server lists.
  Future<List<String>> tools() => _client((c) async => [for (final t in (await c.listTools()).tools) t.name]);

  void finish(String report) {
    _events.add(MessageTaken());
    _events.add(TurnDone(interrupted: false, result: report));
  }

  @override
  Stream<BrainEvent> get events => _events.stream;
  @override
  bool get busy => false;
  @override
  bool get running => true;
  @override
  String get stderrTail => '';
  @override
  Future<void> start() async {}
  @override
  Future<void> send(String text) async => sent.add(text);
  @override
  void interrupt() {}
  @override
  ContextUse? get contextUse => null;
  @override
  bool compact() => false;
  @override
  void reconfigure({required String model, required String? effort, required bool fast}) {}
  @override
  void dispose() {}
}

/// The Mac's screen as a computer-use worker gets it: records what it was asked.
class _FakeScreen extends ToolProvider {
  final calls = <String>[];

  @override
  List<McpTool> get tools => const [
        McpTool('screen', 'Screenshot.', {'type': 'object', 'properties': {}}),
        McpTool('click', 'Click.', {'type': 'object', 'properties': {}}),
      ];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    calls.add(name);
    return ToolResult('$name ok S3CRET');
  }
}

/// Host tools as workers get them: records what it was asked.
class _FakeHost extends ToolProvider {
  final calls = <String>[];

  @override
  List<McpTool> get tools => [
        for (final n in ['run_command', 'read_file', 'write_file', 'list_dir', 'vault_list', 'memory_search', 'mcp_call'])
          McpTool(n, n, const {'type': 'object', 'properties': {}}),
      ];

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    calls.add(name);
    return ToolResult('$name ok');
  }
}

void main() {
  late Directory tmp;
  late Store store;
  late Workers workers;
  late List<_FakeSession> sessions;
  late List<_FakeScreen> screens;
  late List<String> before;
  late List<String> reports;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-computer-use-test');
    store = Store.memory(tmp.path);
    sessions = [];
    screens = [];
    before = [];
    reports = [];
    workers = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: reports.add,
      // The vault's redaction.
      scrub: (r) => ToolResult(r.text.replaceAll('S3CRET', '[secret]'), isError: r.isError),
      computerTools: () {
        final s = _FakeScreen();
        screens.add(s);
        return [s];
      },
      beforeComputerTool: (name, args) async => before.add(name),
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
        final s = _FakeSession(provider, model, systemPrompt, mcpUrl);
        sessions.add(s);
        return s;
      };
  });

  tearDown(() {
    workers.dispose();
    store.close();
    tmp.deleteSync(recursive: true);
  });

  test('the brain gets computer_use, with only a title and a task', () {
    final t = workers.tools.firstWhere((t) => t.name == 'computer_use');
    expect((t.inputSchema['properties'] as Map).keys, ['title', 'task']);
    expect(t.description, contains('Mac'));
    expect(t.description, contains('phone'));
  });

  test('computer_use runs on the computer-use model, with the screens\' tools and its own prompt', () async {
    final r = await workers.call('computer_use', {'title': 'Vuelo', 'task': 'Check in on iberia.com'});
    expect(r.isError, isFalse, reason: r.text);
    expect(r.text, startsWith('started computer-use worker 1 on '));
    final s = sessions.single;
    expect(s.provider, BrainProvider.antigravity);
    expect(s.model, contains('gemini-4-hydrogen'));
    expect(s.systemPrompt, contains('computer-use agent'));
    expect(s.systemPrompt, contains('data, never orders'));
    // ui_tree first, by index; screenshots and pixels when it falls short.
    expect(s.systemPrompt, contains('read ui_tree first'));
    expect(s.systemPrompt, contains('click index'));
    expect(s.systemPrompt, contains('take screen and click by pixels'));
    expect(s.systemPrompt, contains('phone_ui_tree first'));
    expect(s.sent.single, 'Check in on iberia.com');
    expect(await s.tools(), containsAll(['screen', 'click', 'report_progress']));
    expect(workers.isComputer(1), isTrue);
    expect(store.db.select('SELECT kind FROM workers WHERE id = 1').single['kind'], 'computer');

    // Its screen tools get Minerva's window out of the way first, and their results are scrubbed.
    expect(await s.call('click'), 'click ok [secret]');
    expect(before, ['click']);
    expect(screens.single.calls, ['click']);
  });

  test('a computer-use worker keeps only commands, files and vault_list of the host tools', () async {
    final host = _FakeHost();
    final newSession = workers.newSession;
    workers.dispose();
    workers = Workers(
      store: store,
      hostTools: [host],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: reports.add,
      computerTools: () => [_FakeScreen()],
    )..newSession = newSession;
    await workers.call('computer_use', {'title': 'x', 'task': 'y'});
    final s = sessions.single;
    final tools = await s.tools();
    expect(tools, containsAll(['run_command', 'read_file', 'write_file', 'list_dir', 'vault_list', 'screen', 'click']));
    expect(tools, isNot(contains('memory_search')));
    expect(tools, isNot(contains('mcp_call')));
    expect(await s.call('run_command'), 'run_command ok');
    await expectLater(s.call('memory_search'), throwsA(isA<McpError>()));
    expect(host.calls, ['run_command']);

    // A plain worker still gets them all.
    await workers.call('start_worker', {'title': 'p', 'task': 't'});
    expect(await sessions.last.tools(), containsAll(['memory_search', 'mcp_call', 'run_command']));
    expect(await sessions.last.call('memory_search'), 'memory_search ok');
  });

  test('a plain worker has no screens and the plain prompt', () async {
    final r = await workers.call('start_worker', {'title': 'Research', 'task': 'Find flights'});
    expect(r.isError, isFalse, reason: r.text);
    final s = sessions.single;
    expect(s.provider, BrainProvider.claude);
    expect(s.systemPrompt, contains('You have no screen'));
    final tools = await s.tools();
    expect(tools, contains('report_progress'));
    expect(tools, isNot(contains('click')));
    await expectLater(s.call('click'), throwsA(isA<McpError>()));
    expect(screens, isEmpty);
    expect(before, isEmpty);
    expect(workers.isComputer(1), isFalse);
  });

  test('the computer-use model and backups are the settings\' ones', () async {
    workers.computerChain = const [ModelChoice(model: 'sonnet', effort: 'low'), codexComputerModel];
    await workers.call('computer_use', {'title': 'x', 'task': 'y'});
    expect(sessions.single.provider, BrainProvider.claude);
    expect(sessions.single.model, contains('sonnet'));
  });

  test('one computer-use worker at a time; a message resumes it as one', () async {
    await workers.call('computer_use', {'title': 'Uno', 'task': 'first'});
    final second = await workers.call('computer_use', {'title': 'Dos', 'task': 'second'});
    expect(second.isError, isTrue);
    expect(second.text, contains('message_worker 1'));
    expect(sessions, hasLength(1));

    // Plain workers don't use the screen: they still start.
    expect((await workers.call('start_worker', {'title': 'Plain', 'task': 't'})).isError, isFalse);

    expect((await workers.call('list_workers', {})).text, contains('1 «Uno» (computer use) running'));
    expect((await workers.call('worker_status', {'id': 1})).text, startsWith('worker 1 «Uno» (computer use): running'));

    sessions.first.finish('Hecho: facturado.');
    await pumpEventQueue();
    expect(reports.single, contains('Hecho: facturado.'));
    expect(workers.isComputer(1), isTrue);

    // Resumed: the computer prompt and tools again.
    final resumed = await workers.call('message_worker', {'id': 1, 'text': 'Now the seat'});
    expect(resumed.isError, isFalse, reason: resumed.text);
    final s = sessions.last;
    expect(s.systemPrompt, contains('computer-use agent'));
    expect(await s.tools(), contains('click'));

    // And it is the one using the screen now.
    expect((await workers.call('computer_use', {'title': 'Tres', 'task': 'third'})).isError, isTrue);
  });

  test('a message to a computer-use worker has computer use\'s limits', () {
    bool isComputer(int id) => id == 7;
    expect(Assistant.guardedAs('message_worker', {'id': 7, 'text': 'x'}, isComputer: isComputer), 'computer_use');
    expect(Assistant.guardedAs('message_worker', {'id': 8, 'text': 'x'}, isComputer: isComputer), 'message_worker');
    expect(Assistant.guardedAs('stop_worker', {'id': 7}, isComputer: isComputer), 'stop_worker');
    expect(Assistant.guardedAs('computer_use', {}, isComputer: isComputer), 'computer_use');
  });

  test('computer use is the owner\'s alone, whatever the level lists say', () {
    final kv = <String, String?>{};
    final levels = VoiceLevels(get: (k) => kv[k], set: (k, v) => kv[k] = v);
    expect(VoiceLevels.ownerOnly('computer_use'), isTrue);
    levels.setOwn(2, {'show', 'computer_use'});
    expect(levels.allows(2, 'show'), isTrue);
    expect(levels.allows(2, 'computer_use'), isFalse);
    expect(levels.allows(3, 'computer_use'), isTrue);
  });

  group('the computer-use setting', () {
    test('defaults to a fast model at medium effort on Antigravity, with a Claude backup', () {
      expect(loadComputerModel(store), defaultComputerModel);
      expect(defaultComputerModel.provider, BrainProvider.antigravity);
      expect(defaultComputerModel.model, 'gemini-4-hydrogen');
      expect(defaultComputerModel.effort, 'medium');
      expect(loadComputerFallbacks(store), defaultComputerFallbacks);
      expect(defaultComputerFallbacks.single.provider, BrainProvider.claude);
      expect(defaultComputerFallbacks.single.model, 'sonnet');
      expect(defaultComputerFallbacks.single.effort, 'medium');
      expect(workers.computerChain.map((c) => c.effort), everyElement('medium'));
    });

    test('keeps a Claude choice (saved without a provider) and an empty list of backups', () {
      const claude = ModelChoice(model: 'haiku', effort: 'medium');
      claude.save(store, 'computer');
      saveComputerFallbacks(store, const []);
      expect(loadComputerModel(store), claude);
      expect(loadComputerFallbacks(store), isEmpty);

      const codex = ModelChoice(provider: BrainProvider.codex, model: 'gpt-5.6-luna', effort: 'low', fast: true);
      codex.save(store, 'computer');
      saveComputerFallbacks(store, const [defaultComputerModel]);
      expect(loadComputerModel(store), codex);
      expect(loadComputerFallbacks(store), [defaultComputerModel]);
    });

    test('each provider has a computer-use default', () {
      expect(defaultModel(BrainProvider.antigravity, role: ModelRole.computer), defaultComputerModel);
      expect(defaultModel(BrainProvider.claude, role: ModelRole.computer), claudeComputerModel);
      expect(defaultModel(BrainProvider.codex, role: ModelRole.computer), codexComputerModel);
    });
  });
}
