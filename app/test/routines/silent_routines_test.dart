import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/fallback.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/mcp/display_mcp_server.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/routines/routines.dart';
import 'package:minerva/store/secrets.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/vault/vault.dart';
import 'package:minerva/workers/workers.dart';

class _FakeSession implements BrainSession {
  _FakeSession(this.provider, this.systemPrompt, this.mcpUrl);

  final BrainProvider provider;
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

  Future<({String text, bool error})> call(String name, [Map<String, dynamic> args = const {}]) async {
    final r = await _client((c) => c.callTool(CallToolRequest(name: name, arguments: args)));
    return (
      text: r.content.whereType<TextContent>().map((t) => t.text).join(),
      error: r.isError,
    );
  }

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

void main() {
  late Directory tmp;
  late Store store;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-silent-routines-test');
    store = Store.memory(tmp.path);
  });

  tearDown(() {
    store.close();
    tmp.deleteSync(recursive: true);
  });

  test('evaluateCheckScript handles JSON, exit 10, empty output, plain output, errors and timeouts', () {
    final skipJson = Routines.evaluateCheckScript(
      exitCode: 0,
      stdout: '{"wakeAgent": false, "reason": "nothing new"}',
      stderr: '',
    );
    expect((skipJson.wake, skipJson.reason, skipJson.failed), (false, 'nothing new', false));

    final skipTrailing = Routines.evaluateCheckScript(
      exitCode: 0,
      stdout: 'checked 12 items\n{"wakeAgent": false}\n',
      stderr: '',
    );
    expect((skipTrailing.wake, skipTrailing.reason), (false, 'wakeAgent false'));

    final skipCode = Routines.evaluateCheckScript(exitCode: 10, stdout: 'clean', stderr: '');
    expect((skipCode.wake, skipCode.reason), (false, 'exit 10: clean'));

    final skipEmpty = Routines.evaluateCheckScript(exitCode: 0, stdout: '  \n ', stderr: 'warn');
    expect((skipEmpty.wake, skipEmpty.reason), (false, 'empty output'));

    final wakeCtx = Routines.evaluateCheckScript(
      exitCode: 0,
      stdout: '{"wakeAgent": true, "context": "2 failed builds"}',
      stderr: '',
    );
    expect((wakeCtx.wake, wakeCtx.context, wakeCtx.failed), (true, '2 failed builds', false));

    final wakeExtra = Routines.evaluateCheckScript(
      exitCode: 0,
      stdout: '{"wakeAgent": true, "count": 3}',
      stderr: '',
    );
    expect((wakeExtra.wake, wakeExtra.context), (true, '{"wakeAgent": true, "count": 3}'));

    final wakePlain = Routines.evaluateCheckScript(exitCode: 0, stdout: 'new invoice #42', stderr: '');
    expect((wakePlain.wake, wakePlain.context, wakePlain.failed), (true, 'new invoice #42', false));

    final fail = Routines.evaluateCheckScript(exitCode: 2, stdout: 'partial', stderr: 'boom');
    expect((fail.wake, fail.failed, fail.reason), (true, true, 'exit 2'));
    expect(fail.context, contains('boom'));

    final timedOut = Routines.evaluateCheckScript(exitCode: null, stdout: 'out', stderr: '', timedOut: true);
    expect((timedOut.wake, timedOut.failed, timedOut.reason), (true, true, 'timed out'));
    expect(timedOut.context, contains('timed out'));
  });

  test('check_script skips at 0 tokens, wakes with quoted context, respects project cwd and handles errors',
      () async {
    var now = DateTime(2026, 12, 6, 8, 0);
    final fired = <String>[];
    final started = <(String, String, String, String)>[];
    final projectDir = Directory('${tmp.path}/projects/Infra')..createSync(recursive: true);
    File('${projectDir.path}/README.md').writeAsStringSync('Infra checks.\n');
    final vault = await Vault.open('${tmp.path}/vault', keys: MemorySecrets());
    await vault.save('api', 'Test token', [const VaultField('token', 'TOP_SECRET_999')]);

    final r = Routines(
      store: store,
      notify: fired.add,
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      vault: vault,
      protect: ['${tmp.path}/vault'],
      checkTimeout: const Duration(milliseconds: 250),
      home: tmp.path,
      startWorker: (title, task, {required cwd, required origin, onNoUpdate}) async {
        started.add((title, task, cwd, origin));
        return started.length;
      },
      clock: () => now,
    );
    addTearDown(r.dispose);

    // Owner restriction & protected file guard.
    expect(
      (await r.call('routine', {
        'action': 'create',
        'name': 'Guest check',
        'prompt': 'x',
        'schedule': {'type': 'interval', 'minutes': 15},
        'check_script': 'echo ok',
        Routines.levelKey: 2,
      }))
          .isError,
      isTrue,
    );
    expect(
      (await r.call('routine', {
        'action': 'create',
        'name': 'Bad check',
        'prompt': 'x',
        'schedule': {'type': 'interval', 'minutes': 15},
        'check_script': 'cat ${tmp.path}/vault/vault.bin',
      }))
          .isError,
      isTrue,
    );

    // 1. JSON {"wakeAgent": false} skips at 0 tokens.
    final skipJsonCmd = Platform.isWindows
        ? "Write-Output '{\"wakeAgent\": false, \"reason\": \"0 errors\"}'"
        : 'printf \'{"wakeAgent": false, "reason": "0 errors"}\'';
    final created = await r.call('routine', {
      'action': 'create',
      'name': 'Skip JSON',
      'prompt': 'Handle alerts.',
      'schedule': {'type': 'interval', 'minutes': 15},
      'check_script': skipJsonCmd,
    });
    expect(created.text, contains('with check_script'));
    expect((await r.call('list_routines', {})).text, contains('check_script: ${Platform.isWindows ? 'Write-Output' : 'printf'}'));

    // 2. Empty stdout skips.
    await r.call('routine', {
      'action': 'create',
      'name': 'Skip Empty',
      'prompt': 'Do something.',
      'schedule': {'type': 'interval', 'minutes': 15},
      'check_script': Platform.isWindows ? 'exit 0' : 'true',
    });

    // 3. Exit 10 skips.
    await r.call('routine', {
      'action': 'create',
      'name': 'Skip Code 10',
      'prompt': 'Do something.',
      'schedule': {'type': 'interval', 'minutes': 15},
      'check_script': Platform.isWindows ? 'Write-Output "quiet"; exit 10' : 'echo "quiet"; exit 10',
    });

    // 4. Project routine with wakeAgent true + pwd + vault scrubbing.
    final ph = '{{' 'vault:api.token' '}}';
    final infraCmd = Platform.isWindows
        ? '@{wakeAgent=\$true; context=((Get-Location).Path + " " + $ph)} | ConvertTo-Json -Compress'
        : 'printf \'{"wakeAgent": true, "context": "%s %s"}\' "\$(pwd)" "$ph"';
    await r.call('routine', {
      'action': 'create',
      'name': 'Infra Watch',
      'prompt': 'Check failure.',
      'schedule': {'type': 'interval', 'minutes': 15},
      'project': 'Infra',
      'check_script': infraCmd,
    });

    // 5. Failing check_script wakes the brain with error details.
    await r.call('routine', {
      'action': 'create',
      'name': 'Failing Check',
      'prompt': 'Report problem.',
      'schedule': {'type': 'interval', 'minutes': 15},
      'check_script': Platform.isWindows ? '[Console]::Error.WriteLine("broken"); exit 2' : 'echo "broken" >&2; exit 2',
    });

    // 6. Timeout wakes the brain with timeout error.
    await r.call('routine', {
      'action': 'create',
      'name': 'Slow Check',
      'prompt': 'Check slow script.',
      'schedule': {'type': 'interval', 'minutes': 15},
      'check_script': Platform.isWindows ? 'Start-Sleep -Seconds 5' : 'sleep 5',
    });

    now = DateTime(2026, 12, 6, 8, 15);
    r.tick();
    await r.settled;

    // 1..3 skipped -> never woke brain or worker.
    expect((await r.call('list_routines', {'id': 1})).text, contains('skipped 2026-12-06 08:15 (Sun) — check_script: 0 errors'));
    expect((await r.call('list_routines', {'id': 2})).text, contains('skipped 2026-12-06 08:15 (Sun) — check_script: empty output'));
    expect((await r.call('list_routines', {'id': 3})).text, contains('skipped 2026-12-06 08:15 (Sun) — check_script: exit 10: quiet'));

    // 4 woke project worker with quoted scrubbed context in project cwd.
    expect(started, hasLength(1));
    expect(started.single.$1, 'Infra Watch');
    expect(started.single.$2, contains('Check failure.'));
    expect(started.single.$2, contains('check_script output:\n<<<check_script '));
    expect(started.single.$2, contains('Infra'));
    expect(started.single.$2, contains('vault:api.token'));
    expect(started.single.$2, isNot(contains('TOP_SECRET_999')));

    // 5 and 6 woke brain with failure details (routines 1..3 stayed 0 tokens).
    expect(fired, hasLength(2));
    expect(fired[0], startsWith('[routine 5 «Failing Check»'));
    expect(fired[0], contains('check_script failed (exit 2):'));
    expect(fired[0], contains('│ broken'));
    expect(fired[1], startsWith('[routine 6 «Slow Check»'));
    expect(fired[1], contains('check_script failed (timed out):'));

    // Update "" removes check_script.
    final updated = await r.call('routine', {'action': 'update', 'id': 1, 'check_script': ''});
    expect(updated.text, isNot(contains('with check_script')));
    expect(store.db.select('SELECT check_script FROM routines WHERE id = 1').single['check_script'], isNull);

    // Missed project routine with check_script: logging ran evaluates check_script before launching worker.
    now = DateTime(2026, 12, 6, 9, 0);
    await r.call('routine', {'action': 'update', 'id': 4, 'check_script': Platform.isWindows ? "Write-Output '{\"wakeAgent\": false, \"reason\": \"recovered\"}'" : 'printf \'{"wakeAgent": false, "reason": "recovered"}\''});
    now = DateTime(2026, 12, 6, 10, 0); // missed
    r.tick();
    await r.settled;
    final missedRun = store.db.select("SELECT id FROM routine_runs WHERE routine_id = 4 AND status = 'missed'").single['id'] as int;
    final logged = await r.call('routine', {'action': 'log', 'run': missedRun, 'status': 'ran'});
    expect(logged.text, 'logged run $missedRun as skipped (check_script: recovered)');
    expect(started, hasLength(1));
  });

  test('project routine workers get routine_no_update to finish silently without waking brain or overwriting project_status',
      () async {
    var now = DateTime(2026, 12, 6, 9, 0);
    final brainNotes = <String>[];
    final sessions = <_FakeSession>[];
    File('${tmp.path}/projects/Menta/README.md')
      ..createSync(recursive: true)
      ..writeAsStringSync('Menta Systems.\n');
    store.setProjectStatus('Menta', 'Todo estable desde ayer.');

    final workers = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: brainNotes.add,
      scrub: (r) => ToolResult(r.text.replaceAll('S3CRET', '[secret]'), isError: r.isError),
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
        final s = _FakeSession(provider, systemPrompt, mcpUrl);
        sessions.add(s);
        return s;
      };
    addTearDown(workers.dispose);

    // 1. Plain non-routine worker does NOT get routine_no_update.
    await workers.call('start_worker', {'title': 'Normal', 'task': 'Do work'});
    final plain = sessions.last;
    expect(await plain.tools(), isNot(contains('routine_no_update')));
    await expectLater(plain.call('routine_no_update', {'reason': 'nope'}), throwsA(isA<McpError>()));
    plain.finish('Normal done.');
    await pumpEventQueue();
    brainNotes.clear();

    // 2. Project routine worker gets routine_no_update, records no_update silently without notifying brain.
    final routines = Routines(
      store: store,
      notify: brainNotes.add,
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      startWorker: (title, task, {required cwd, required origin, onNoUpdate}) =>
          workers.start(title, task, cwd: cwd, origin: origin, onNoUpdate: onNoUpdate),
      clock: () => now,
    );
    addTearDown(routines.dispose);

    await routines.call('routine', {
      'action': 'create',
      'name': 'Daily Leads',
      'prompt': 'Check leads.',
      'schedule': {'type': 'interval', 'minutes': 60},
      'project': 'Menta',
    });

    now = DateTime(2026, 12, 6, 10, 0);
    routines.tick();
    await routines.settled;
    final rw = sessions.last;
    expect(await rw.tools(), contains('routine_no_update'));
    expect(rw.systemPrompt, contains('routine_no_update'));

    final res = await rw.call('routine_no_update', {'reason': 'sin novedades S3CRET'});
    expect(res.error, isFalse);
    expect(res.text, contains('[secret]'));

    rw.finish('');
    await pumpEventQueue();
    expect(brainNotes, isEmpty, reason: 'silent routine run must not wake the voice assistant');
    expect(store.projectStatus('Menta'), 'Todo estable desde ayer.',
        reason: 'routine_no_update must not overwrite existing project_status');
    final history = (await routines.call('list_routines', {'id': 1})).text;
    expect(history, contains('no update 2026-12-06 10:00 (Sun) — worker 2: sin novedades [secret]'));

    // 3. Fallback provider preserves routine_no_update, and failure still notifies brain even if called before crashing.
    workers.chain = const [
      ModelChoice(model: 'opus', effort: 'high'),
      ModelChoice(provider: BrainProvider.antigravity, model: 'gemini-4-neon', effort: 'high'),
    ];
    now = DateTime(2026, 12, 6, 11, 0);
    routines.tick();
    await routines.settled;
    final firstTry = sessions.last;
    firstTry.finish('', error: '429 limit', limit: const ProviderLimit(LimitReason.usage));
    await pumpEventQueue();
    final secondTry = sessions.last;
    expect(secondTry.provider, BrainProvider.antigravity);
    expect(await secondTry.tools(), contains('routine_no_update'));

    await secondTry.call('routine_no_update', {'reason': 'trying silent'});
    secondTry.finish('', error: 'unexpected crash');
    await pumpEventQueue();
    expect(brainNotes, hasLength(1), reason: 'failed worker must still notify the brain');
    expect(brainNotes.single, contains('failed'));

    // routine log also accepts status no_update directly.
    final manual = await routines.call('routine', {'action': 'log', 'run': 1, 'status': 'no_update', 'result': 'manual'});
    expect(manual.isError, isFalse);
    expect((await routines.call('list_routines', {'id': 1})).text, contains('no update'));
  });
}
