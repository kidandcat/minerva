import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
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

  /// Calls [name] on the worker's MCP server and returns the full MCP result.
  Future<CallToolResult> callRaw(String name, [Map<String, dynamic> args = const {}]) =>
      _client((c) => c.callTool(CallToolRequest(name: name, arguments: args)));

  /// Calls [name] on the worker's MCP server, as the agent would.
  Future<String> call(String name, [Map<String, dynamic> args = const {}]) async {
    final r = await callRaw(name, args);
    return (r.content.first as TextContent).text;
  }

  /// The tools the worker's MCP server lists.
  Future<List<String>> tools() => _client((c) async => [for (final t in (await c.listTools()).tools) t.name]);

  void finish(String report, {String? error, ProviderLimit? limit}) {
    _events.add(MessageTaken());
    _events.add(TurnDone(interrupted: false, result: report, error: error, limit: limit));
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
    expect(t.description, contains(HostPlatform.deviceLabel()));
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

  test('a plain worker has computer_use (not direct screen tools) and the plain prompt', () async {
    final r = await workers.call('start_worker', {'title': 'Research', 'task': 'Find flights'});
    expect(r.isError, isFalse, reason: r.text);
    final s = sessions.single;
    expect(s.provider, BrainProvider.claude);
    expect(s.systemPrompt, contains('You have no screen'));
    expect(s.systemPrompt, contains('computer_use'));
    final tools = await s.tools();
    expect(tools, containsAll(['report_progress', 'computer_use']));
    expect(tools, isNot(contains('click')));
    expect(tools, isNot(contains('screen')));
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
    // Other tools' ids are text (vault_request's form is "vault-<name>"): never a cast error.
    expect(Assistant.guardedAs('form', {'id': 'vault-stitch'}, isComputer: isComputer), 'form');
    expect(Assistant.guardedAs('message_worker', {'id': '7', 'text': 'x'}, isComputer: isComputer), 'message_worker');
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

  group('worker-launched computer_use', () {
    Future<_FakeSession> waitForSession(int index) async {
      for (var i = 0; i < 120; i++) {
        if (sessions.length > index && sessions[index].sent.isNotEmpty) return sessions[index];
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      throw StateError('timed out waiting for session $index (${sessions.length} created)');
    }

    String textOf(CallToolResult r) => r.content.whereType<TextContent>().map((t) => t.text).join();

    test('plain worker delegates screen work synchronously on computerChain without notify or project contamination',
        () async {
      File('${tmp.path}/projects/Casa/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('Reforma de la casa.\n');
      workers.computerChain = const [ModelChoice(model: 'sonnet', effort: 'low'), defaultComputerModel];

      final started = await workers.call('start_worker', {
        'title': 'Presupuesto',
        'task': 'Revisa la web del proveedor',
        'project': 'Casa',
      });
      expect(started.isError, isFalse, reason: started.text);
      final parent = await waitForSession(0);

      final callFuture = parent.callRaw('computer_use', {
        'title': 'Mirar portal',
        'task': 'Abre el portal y lee el importe',
      });
      final child = await waitForSession(1);

      expect(child.provider, BrainProvider.claude);
      expect(child.model, contains('sonnet'));
      expect(child.sent.single, 'Abre el portal y lee el importe');
      expect(child.systemPrompt, contains('computer-use agent'));
      expect(await child.tools(), containsAll(['screen', 'click', 'report_progress']));
      expect(workers.isComputer(2), isTrue);

      final row = store.db.select('SELECT kind, origin, cwd FROM workers WHERE id = 2').single;
      expect(row['kind'], 'computer');
      expect(row['origin'], 'worker 1 «Presupuesto»');
      expect(row['cwd'], isNull);
      expect(workers.adHocBoard().map((w) => w.id), contains(2));
      expect((await workers.call('list_workers', {})).text, contains('2 «Mirar portal» (computer use) running'));
      expect((await workers.call('worker_status', {'id': 2})).text, contains('started by: worker 1 «Presupuesto»'));

      expect(await child.call('click'), 'click ok [secret]');
      expect(before, ['click']);

      child.finish('Hecho: total 420 EUR, clave S3CRET.');
      final result = await callFuture;
      expect(result.isError, isFalse);
      final text = textOf(result);
      expect(text, contains('computer-use worker 2'));
      expect(text, contains('<<<report '));
      expect(text, contains('total 420 EUR'));
      expect(text, contains('[secret]'));
      expect(text, isNot(contains('S3CRET')));

      // Child report goes only to the parent worker, never to the main brain, and does not touch project_status.
      expect(reports, isEmpty);
      expect(store.projectStatus('Casa'), isNull);

      parent.finish('Hecho: portal comprobado en 420 EUR.');
      await pumpEventQueue();
      expect(reports.single, contains('420 EUR'));
      expect(store.projectStatus('Casa'), 'Hecho: portal comprobado en 420 EUR.');
    });

    test('anti-recursion: computer-use workers never get computer_use whether launched by brain or worker',
        () async {
      await workers.call('computer_use', {'title': 'Directo', 'task': 'Haz algo'});
      final brainChild = await waitForSession(0);
      expect(await brainChild.tools(), isNot(contains('computer_use')));
      await expectLater(brainChild.call('computer_use', {'title': 'x', 'task': 'y'}), throwsA(isA<McpError>()));
      brainChild.finish('Hecho');
      await pumpEventQueue();

      await workers.call('start_worker', {'title': 'Padre', 'task': 'Delega'});
      final parent = await waitForSession(1);
      final fut = parent.callRaw('computer_use', {'title': 'Hijo', 'task': 'Usa pantalla'});
      final workerChild = await waitForSession(2);
      expect(await workerChild.tools(), isNot(contains('computer_use')));
      await expectLater(workerChild.call('computer_use', {'title': 'x', 'task': 'y'}), throwsA(isA<McpError>()));
      workerChild.finish('Hecho');
      expect((await fut).isError, isFalse);
      parent.finish('Listo');
      await pumpEventQueue();
    });

    test('mutual exclusion queues worker computer_use requests in FIFO order while brain fails fast', () async {
      await workers.call('computer_use', {'title': 'Cerebro', 'task': 'Primero'});
      final brainComp = await waitForSession(0);

      await workers.call('start_worker', {'title': 'Uno', 'task': 'Tarea 1'});
      final p1 = await waitForSession(1);
      await workers.call('start_worker', {'title': 'Dos', 'task': 'Tarea 2'});
      final p2 = await waitForSession(2);

      final fut1 = p1.callRaw('computer_use', {'title': 'Pantalla 1', 'task': 'En cola 1'});
      await pumpEventQueue();
      final fut2 = p2.callRaw('computer_use', {'title': 'Pantalla 2', 'task': 'En cola 2'});
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // Nothing extra started while #1 holds the screen, and the brain still gets an immediate busy error.
      expect(sessions, hasLength(3));
      final busyBrain = await workers.call('computer_use', {'title': 'Otro', 'task': 'Choque'});
      expect(busyBrain.isError, isTrue);
      expect(busyBrain.text, contains('message_worker 1'));

      // Finishing #1 starts p1's child first (FIFO), while p2 stays queued and the brain sees the new holder.
      brainComp.finish('Uno listo');
      final c1 = await waitForSession(3);
      expect(c1.sent.single, 'En cola 1');
      expect(sessions, hasLength(4));
      final busyDuringC1 = await workers.call('computer_use', {'title': 'Otro2', 'task': 'Choque 2'});
      expect(busyDuringC1.isError, isTrue);
      expect(busyDuringC1.text, contains('message_worker 4'));

      c1.finish('Cola 1 hecha');
      final r1 = await fut1;
      expect(r1.isError, isFalse);
      expect(textOf(r1), contains('Cola 1 hecha'));

      final c2 = await waitForSession(4);
      expect(c2.sent.single, 'En cola 2');
      c2.finish('Cola 2 hecha');
      final r2 = await fut2;
      expect(r2.isError, isFalse);
      expect(textOf(r2), contains('Cola 2 hecha'));

      p1.finish('P1 ok');
      p2.finish('P2 ok');
      await pumpEventQueue();
    });

    test('waiting worker times out cleanly if screen stays busy and does not start late', () async {
      final newSession = workers.newSession;
      workers.dispose();
      workers = Workers(
        store: store,
        hostTools: const [],
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        notify: reports.add,
        computerTools: () => [_FakeScreen()],
        computerWaitTimeout: const Duration(milliseconds: 80),
      )..newSession = newSession;

      await workers.call('computer_use', {'title': 'Ocupado', 'task': 'Largo'});
      final holder = await waitForSession(0);

      await workers.call('start_worker', {'title': 'Esperando', 'task': 'Intenta'});
      final parent = await waitForSession(1);

      final res = await parent.callRaw('computer_use', {'title': 'Tarde', 'task': 'Nunca'});
      expect(res.isError, isTrue);
      expect(textOf(res), contains('timed out waiting'));
      expect(textOf(res), contains('worker 1'));

      holder.finish('Por fin');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(sessions, hasLength(2));
      parent.finish('Sin pantalla');
      await pumpEventQueue();
    });

    test('child failure, stopping child, stopping running parent and stopping queued parent release the lock',
        () async {
      // 1. Child fails.
      await workers.call('start_worker', {'title': 'P1', 'task': 'T1'});
      final p1 = await waitForSession(0);
      final futFail = p1.callRaw('computer_use', {'title': 'Falla', 'task': 'Rompe'});
      final c1 = await waitForSession(1);
      c1.finish('', error: 'boom');
      final failRes = await futFail;
      expect(failRes.isError, isTrue);
      expect(textOf(failRes), contains('failed'));
      expect(textOf(failRes), contains('boom'));
      expect(reports, isEmpty);

      // 2. Stopping the child unblocks the parent with an error and passes the lock to the next queued worker.
      await workers.call('start_worker', {'title': 'P2', 'task': 'T2'});
      final p2 = await waitForSession(2);
      final futStoppedChild = p1.callRaw('computer_use', {'title': 'C2', 'task': 'Stop child'});
      await waitForSession(3); // worker id 4
      final futQueued = p2.callRaw('computer_use', {'title': 'C3', 'task': 'Next'});
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect((await workers.call('stop_worker', {'id': 4})).isError, isFalse);
      final stoppedChildRes = await futStoppedChild;
      expect(stoppedChildRes.isError, isTrue);
      expect(textOf(stoppedChildRes), contains('was stopped'));
      expect(reports, isEmpty);

      final c3 = await waitForSession(4); // worker id 5, launched for p2
      expect(c3.sent.single, 'Next');

      // 3. Stopping a queued waiter cancels it so it never launches when the lock frees.
      await workers.call('start_worker', {'title': 'P3', 'task': 'T3'}); // worker id 6
      final p3 = await waitForSession(5);
      final futCancelledWaiter = p3.callRaw('computer_use', {'title': 'C4', 'task': 'Skip me'});
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect((await workers.call('stop_worker', {'id': 6})).isError, isFalse);
      final cancelledRes = await futCancelledWaiter;
      expect(cancelledRes.isError, isTrue);
      expect(textOf(cancelledRes), contains('stopped'));

      // 4. Stopping p2 while c3 is running stops both p2 and c3 and frees the lock.
      expect((await workers.call('stop_worker', {'id': 3})).isError, isFalse);
      final p2ChildRes = await futQueued;
      expect(p2ChildRes.isError, isTrue);
      expect(store.db.select('SELECT status FROM workers WHERE id = 3').single['status'], 'stopped');
      expect(store.db.select('SELECT status FROM workers WHERE id = 5').single['status'], 'stopped');

      final afterStop = await workers.call('computer_use', {'title': 'Libre', 'task': 'Ya libre'});
      expect(afterStop.isError, isFalse, reason: afterStop.text);
      final freeChild = await waitForSession(6);
      freeChild.finish('Libre ok');
      p1.finish('P1 fin');
      await pumpEventQueue();
    });

    test('child provider fallback keeps the screen lock until the fallback session finishes', () async {
      workers.computerChain = const [defaultComputerModel, claudeComputerModel];
      await workers.call('start_worker', {'title': 'Padre', 'task': 'Usa pantalla'});
      final parent = await waitForSession(0);

      final fut = parent.callRaw('computer_use', {'title': 'Con fallback', 'task': 'Haz algo'});
      final firstAttempt = await waitForSession(1);
      expect(firstAttempt.provider, BrainProvider.antigravity);

      firstAttempt.finish('', error: '429 quota', limit: const ProviderLimit(LimitReason.usage));
      final fallbackAttempt = await waitForSession(2);
      expect(fallbackAttempt.provider, BrainProvider.claude);
      expect(fallbackAttempt.model, contains('sonnet'));

      // Lock must still be held during fallback.
      expect((await workers.call('computer_use', {'title': 'Choque', 'task': 'No'})).isError, isTrue);

      fallbackAttempt.finish('Hecho desde fallback');
      final res = await fut;
      expect(res.isError, isFalse);
      expect(textOf(res), contains('Hecho desde fallback'));
      expect(reports, isEmpty);

      // Lock is released once the fallback finishes.
      final next = await workers.call('computer_use', {'title': 'Siguiente', 'task': 'Adelante'});
      expect(next.isError, isFalse, reason: next.text);
      (await waitForSession(3)).finish('Ok');
      parent.finish('Padre listo');
      await pumpEventQueue();
    });

    test('trust level gate blocks computer_use on webhook/low-level workers, and resuming child notifies brain',
        () async {
      expect(Assistant.workerAllowsComputer(thirdPartyTurn: false, turnLevel: 3), isTrue);
      expect(Assistant.workerAllowsComputer(thirdPartyTurn: true, turnLevel: 3), isFalse);
      expect(Assistant.workerAllowsComputer(thirdPartyTurn: false, turnLevel: 2), isFalse);

      // Restricted worker (webhook or speaker below level 3) never sees computer_use, even after message_worker.
      final restricted = await workers.call('start_worker', {
        'title': 'Webhook',
        'task': 'Solo leer',
        Workers.allowComputerKey: false,
      });
      expect(restricted.isError, isFalse, reason: restricted.text);
      final rw = await waitForSession(0);
      expect(await rw.tools(), isNot(contains('computer_use')));
      expect(rw.systemPrompt, isNot(contains('call computer_use')));
      await expectLater(rw.call('computer_use', {'title': 'x', 'task': 'y'}), throwsA(isA<McpError>()));
      expect(store.db.select('SELECT kind FROM workers WHERE id = 1').single['kind'], 'no_computer');

      rw.finish('Leído');
      await pumpEventQueue();
      reports.clear();

      await workers.call('message_worker', {'id': 1, 'text': 'Sigue', Workers.allowComputerKey: true});
      final resumedRw = await waitForSession(1);
      expect(await resumedRw.tools(), isNot(contains('computer_use')));
      resumedRw.finish('Fin');
      await pumpEventQueue();
      reports.clear();

      // A finished worker-launched computer_use resumed later by the brain notifies the brain normally.
      await workers.call('start_worker', {'title': 'Normal', 'task': 'Usa pantalla'});
      final parent = await waitForSession(2);
      final fut = parent.callRaw('computer_use', {'title': 'Hijo', 'task': 'Paso 1'});
      final child = await waitForSession(3);
      child.finish('Paso 1 ok');
      await fut;
      expect(reports, isEmpty);

      final resumedChild = await workers.call('message_worker', {'id': 3, 'text': 'Paso 2'});
      expect(resumedChild.isError, isFalse, reason: resumedChild.text);
      final child2 = await waitForSession(4);
      expect(child2.systemPrompt, contains('computer-use agent'));
      child2.finish('Paso 2 ok');
      await pumpEventQueue();
      expect(reports.single, contains('Paso 2 ok'));

      parent.finish('Todo listo');
      await pumpEventQueue();
    });
  });
}
