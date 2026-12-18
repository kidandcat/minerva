import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/telegram/telegram.dart';
import 'package:minerva/telegram/telegram_proactive.dart';
import 'package:minerva/todos/todos.dart';
import 'package:minerva/usage/usage.dart';
import 'package:minerva/workers/workers.dart';

class _FakeUsage extends ChangeNotifier implements UsageSource {
  @override
  List<ProviderUsage> shown = const [];
}

void main() {
  late Directory tmp;
  late Store store;
  late Projects projects;
  late Todos todos;
  late _FakeUsage usage;
  late DateTime now;
  late int runningWorkers;
  late bool assistantBusy;
  late bool enabled;
  late List<(String method, Map<String, dynamic> body)> tgCalls;
  late List<(String system, String user)> generateCalls;
  late List<({String title, String task, String? cwd, String? origin})> launchedWorkers;
  late List<bool> proactivePersistLog;
  late Telegram telegram;
  late TelegramProactive proactive;

  Future<String?> Function(String, String)? generateImpl;
  Future<int> Function(String, String, {String? cwd, String? origin})? startWorkerImpl;

  List<ProviderUsage> greenWeeklyUsage(DateTime t, {BrainProvider provider = BrainProvider.claude}) => [
        ProviderUsage(
          provider,
          [
            UsageWindow(kind: UsageKind.session, used: 10, resetsAt: t.add(const Duration(hours: 2))),
            // 4 days into a 7-day week with 20 % spent -> ~35 % projected (green <= 70 %).
            UsageWindow(kind: UsageKind.week, used: 20, resetsAt: t.add(const Duration(days: 3))),
          ],
          readAt: t,
        ),
      ];

  void addProject(String name, {String? readme, String? status}) {
    final dir = Directory('${projects.dir}/$name')..createSync(recursive: true);
    File('${dir.path}/README.md').writeAsStringSync(readme ?? '# $name\nDemo project for $name.');
    if (status != null) {
      File('${dir.path}/STATUS.md').writeAsStringSync(status);
    }
  }

  void insertFinishedWorker(DateTime finishedAt, {String title = 'Past task', String status = 'done'}) {
    store.db.execute(
      'INSERT INTO workers(title, task, status, session_id, started, finished) VALUES (?, ?, ?, ?, ?, ?)',
      [
        title,
        'task',
        status,
        'sid',
        finishedAt.subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
        finishedAt.millisecondsSinceEpoch,
      ],
    );
  }

  List<ProjectInfo> fakeBoard({int limit = 30}) {
    final openByProject = todos.openByProject();
    return [
      for (final p in projects.list().take(limit))
        ProjectInfo(
          name: p.name,
          summary: p.summary,
          status: store.projectStatus(p.name) ?? p.summary,
          stats: store.projectStatsFor(p.name),
          todos: openByProject[p.name.toLowerCase()] ?? const [],
          modified: Projects.modified('${projects.dir}/${p.name}'),
        ),
    ];
  }

  setUp(() {
    languageSetting.value = 'es';
    tmp = Directory.systemTemp.createTempSync('minerva-proactive-test');
    store = Store.memory(tmp.path);
    projects = Projects('${tmp.path}/projects', home: tmp.path);
    todos = Todos(store: store, projects: projects);
    usage = _FakeUsage();
    // 14:30 local time (outside quiet hours 00:00–08:00).
    now = DateTime(2026, 12, 17, 14, 30);
    runningWorkers = 0;
    assistantBusy = false;
    enabled = true;
    tgCalls = [];
    generateCalls = [];
    launchedWorkers = [];
    proactivePersistLog = [];
    generateImpl = null;
    startWorkerImpl = null;

    var nextMsgId = 100;
    final client = MockClient((req) async {
      final method = req.url.pathSegments.last;
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      tgCalls.add((method, body));
      if (method == 'sendMessage') {
        return http.Response(jsonEncode({'ok': true, 'result': {'message_id': ++nextMsgId}}), 200);
      }
      return http.Response(jsonEncode({'ok': true, 'result': true}), 200);
    });

    telegram = Telegram(
      token: () => 'TEST-TOKEN',
      chatId: () => 42,
      dir: '${tmp.path}/telegram',
      onMessage: (_) {},
      onLastSentProactive: proactivePersistLog.add,
      api: 'https://api.test',
      client: () => client,
    );

    proactive = TelegramProactive(
      store: store,
      projects: projects,
      todos: todos,
      telegram: telegram,
      usage: usage,
      runningWorkersCount: () => runningWorkers,
      isAssistantBusy: () => assistantBusy,
      isEnabled: () => enabled,
      projectsBoard: fakeBoard,
      generate: (sys, usr) async {
        generateCalls.add((sys, usr));
        if (generateImpl != null) return generateImpl!(sys, usr);
        return jsonEncode([
          {
            'title': 'Añadir tests de regresión',
            'project': 'alpha',
            'why': 'El módulo de pagos cambió ayer y todavía no tiene cobertura de casos límite.',
            'prompt': 'Revisa el módulo de pagos en alpha y añade tests unitarios para reembolsos y errores de red.',
          },
          {
            'title': 'Revisar backlog de beta',
            'project': 'Beta',
            'why': 'Hay dos to-dos abiertos y STATUS.md marca la auditoría como siguiente paso.',
            'prompt': 'Ejecuta la auditoría de rendimiento de beta y documenta los hallazgos en STATUS.md.',
          },
        ]);
      },
      startWorker: (title, task, {cwd, origin}) async {
        launchedWorkers.add((title: title, task: task, cwd: cwd, origin: origin));
        if (startWorkerImpl != null) return startWorkerImpl!(title, task, cwd: cwd, origin: origin);
        return 700 + launchedWorkers.length;
      },
      clock: () => now,
      language: () => 'es',
    );
  });

  tearDown(() async {
    languageSetting.value = null;
    proactive.dispose();
    await telegram.close();
    store.close();
    tmp.deleteSync(recursive: true);
  });

  group('trigger eligibility (0 tokens when blocked)', () {
    setUp(() {
      addProject('alpha', status: 'Pending: regression tests for checkout.');
      usage.shown = greenWeeklyUsage(now);
      insertFinishedWorker(now.subtract(const Duration(hours: 2)));
      store.addMessage('user', 'hola', ts: now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch);
    });

    test('fires when idle >= 1 h, weekly limits green, last Telegram msg NOT proactive, active hours', () async {
      addProject('beta', readme: '# Beta\nApp project');
      todos.add('Auditar rendimiento', project: 'beta');
      todos.add('Comprar cable USB-C');

      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, isNull);
      expect(res.didSend, isTrue);
      expect(res.sent, hasLength(2));
      expect(generateCalls, hasLength(1));

      // Context passed to LLM includes STATUS.md, README.md, project todos, and generic todos.
      final userPrompt = generateCalls.single.$2;
      expect(userPrompt, contains('STATUS.md:'));
      expect(userPrompt, contains('Pending: regression tests for checkout.'));
      expect(userPrompt, contains('Auditar rendimiento'));
      expect(userPrompt, contains('Comprar cable USB-C'));

      // Sent two independent Telegram messages with inline launch buttons.
      final sentMsgs = [for (final (m, b) in tgCalls) if (m == 'sendMessage') b];
      expect(sentMsgs, hasLength(2));
      for (var i = 0; i < 2; i++) {
        final markup = sentMsgs[i]['reply_markup'] as Map<String, dynamic>;
        final row = (markup['inline_keyboard'] as List).single as List;
        final btn = row.single as Map<String, dynamic>;
        expect(btn['text'], '🚀 Lanzar');
        expect(btn['callback_data'], '${TelegramProactive.launchPrefix}${res.sent[i].id}');
      }
      expect(res.sent[0].project, 'alpha');
      expect(res.sent[1].project, 'beta', reason: 'project name normalized to canonical folder spelling');
      expect(res.sent[0].telegramMessageId, 101);
      expect(res.sent[1].telegramMessageId, 102);

      // Marked as proactive in Telegram channel state and persisted.
      expect(telegram.lastSentProactive, isTrue);
      expect(proactivePersistLog, [true]);

      // Subsequent check is immediately blocked at 0 tokens by strict anti-spam rule.
      now = now.add(const Duration(hours: 3));
      usage.shown = greenWeeklyUsage(now);
      final second = await proactive.checkAndSuggest();
      expect(second.blockedBy, ProactiveBlockReason.lastMessageProactive);
      expect(generateCalls, hasLength(1), reason: 'strict anti-spam must spend 0 tokens');
    });

    test('caps suggestions to at most 4 independent messages', () async {
      generateImpl = (_, _) async => jsonEncode([
            for (var i = 1; i <= 6; i++)
              {
                'title': 'Tarea $i',
                'project': 'alpha',
                'why': 'Motivo $i.',
                'prompt': 'Haz la tarea $i.',
              },
          ]);

      final res = await proactive.checkAndSuggest();
      expect(res.sent, hasLength(4));
      final sentMsgs = [for (final (m, b) in tgCalls) if (m == 'sendMessage') b];
      expect(sentMsgs, hasLength(4));
    });

    test('blocks at 0 tokens when a worker is currently running', () async {
      runningWorkers = 1;
      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.workerRunning);
      expect(generateCalls, isEmpty);
    });

    test('blocks at 0 tokens when assistant is busy', () async {
      assistantBusy = true;
      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.assistantBusy);
      expect(generateCalls, isEmpty);
    });

    test('blocks at 0 tokens when last worker finished less than 1 hour ago', () async {
      insertFinishedWorker(now.subtract(const Duration(minutes: 59)));
      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.recentWorker);
      expect(generateCalls, isEmpty);

      // At exactly 1 hour elapsed, it becomes eligible.
      now = now.add(const Duration(minutes: 1));
      usage.shown = greenWeeklyUsage(now);
      expect(proactive.checkEligibility(), isNull);
    });

    test('blocks at 0 tokens when last user message was less than 1 hour ago', () async {
      store.addMessage('user', 'acabo de hablar', ts: now.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch);
      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.recentUserMessage);
      expect(generateCalls, isEmpty);
    });

    test('blocks at 0 tokens when live user activity was recorded less than 1 hour ago', () async {
      proactive.recordUserActivity(now.subtract(const Duration(minutes: 15)));
      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.recentUserMessage);
      expect(generateCalls, isEmpty);
    });

    test('blocks at 0 tokens when weekly usage limits are not green (empty, yellow, orange, red, or scoped)', () async {
      // No usage readings yet.
      usage.shown = const [];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      // Only 5-hour session window (no weekly window).
      usage.shown = [
        ProviderUsage(
          BrainProvider.claude,
          [UsageWindow(kind: UsageKind.session, used: 10, resetsAt: now.add(const Duration(hours: 3)))],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      // Weekly limit transitioning yellow (> 70 % projected: 45 % spent at 50 % of week -> 90 %).
      usage.shown = [
        ProviderUsage(
          BrainProvider.claude,
          [UsageWindow(kind: UsageKind.week, used: 45, resetsAt: now.add(const Duration(days: 3, hours: 12)))],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      // Two providers: one green, one red -> blocked.
      usage.shown = [
        ...greenWeeklyUsage(now, provider: BrainProvider.antigravity),
        ProviderUsage(
          BrainProvider.claude,
          [UsageWindow(kind: UsageKind.week, used: 80, resetsAt: now.add(const Duration(days: 3)))],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      // Claude plan week green, but scoped model weekly limit (Fable) red -> blocked (matches dialRings).
      usage.shown = [
        ProviderUsage(
          BrainProvider.claude,
          [
            UsageWindow(kind: UsageKind.week, used: 20, resetsAt: now.add(const Duration(days: 3))),
            UsageWindow(kind: UsageKind.week, used: 80, resetsAt: now.add(const Duration(days: 3)), scope: 'Fable'),
          ],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);
      expect(generateCalls, isEmpty);

      // Antigravity Gemini week green with spent Claude/GPT third-party bucket -> allowed (matches dialRings).
      usage.shown = [
        ProviderUsage(
          BrainProvider.antigravity,
          [
            UsageWindow(kind: UsageKind.week, used: 15, resetsAt: now.add(const Duration(days: 3))),
            UsageWindow(
              kind: UsageKind.week,
              used: 100,
              resetsAt: now.add(const Duration(days: 3)),
              scope: 'Claude/GPT',
            ),
          ],
          readAt: now,
        ),
      ];
      expect(proactive.checkEligibility(), isNull);
    });

    test('blocks at 0 tokens during quiet hours (00:00–08:00) and allows 08:00–23:59', () async {
      for (final (h, m) in [(0, 0), (3, 30), (7, 59)]) {
        now = DateTime(2026, 12, 18, h, m);
        usage.shown = greenWeeklyUsage(now);
        final res = await proactive.checkAndSuggest();
        expect(res.blockedBy, ProactiveBlockReason.quietHours, reason: '$h:$m should be quiet');
      }
      expect(generateCalls, isEmpty);

      for (final (h, m) in [(8, 0), (23, 59)]) {
        now = DateTime(2026, 12, 18, h, m);
        usage.shown = greenWeeklyUsage(now);
        expect(proactive.checkEligibility(), isNull, reason: '$h:$m should be active');
      }
    });

    test('blocks at 0 tokens when disabled via settings toggle', () async {
      enabled = false;
      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.disabled);
      expect(generateCalls, isEmpty);
    });

    test('blocks at 0 tokens when last Telegram message was already proactive and unblocks after normal send', () async {
      // Simulate persisted proactive state from an earlier run.
      await telegram.sendInteractive('💡 **Old suggestion**', proactive: true);
      expect(telegram.lastSentProactive, isTrue);

      final blocked = await proactive.checkAndSuggest();
      expect(blocked.blockedBy, ProactiveBlockReason.lastMessageProactive);
      expect(generateCalls, isEmpty);

      // A normal non-proactive Telegram reply clears the anti-spam lock.
      await telegram.send('Aquí tienes el informe del worker.');
      expect(telegram.lastSentProactive, isFalse);

      final allowed = await proactive.checkAndSuggest();
      expect(allowed.didSend, isTrue);
      expect(generateCalls, hasLength(1));
    });

    test('aborts without sending if a worker starts while generation is in flight', () async {
      generateImpl = (_, _) async {
        runningWorkers = 1;
        return jsonEncode([
          {'title': 'Tarea tardía', 'project': 'alpha', 'why': 'Motivo', 'prompt': 'Hazlo'},
        ]);
      };

      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.workerRunning);
      expect(res.sent, isEmpty);
      expect(tgCalls, isEmpty);
      expect(telegram.lastSentProactive, isFalse);
    });
  });

  group('manual triggerNow()', () {
    test('fires immediately ignoring toggle, quiet hours, idle wait, lastSentProactive, busy/workers, limits and cooldown',
        () async {
      addProject('alpha', status: 'Next: ship feature.');
      addProject('beta', readme: '# Beta\nSecond project.');

      // Activate EVERY automatic block simultaneously.
      enabled = false;
      now = DateTime(2026, 12, 18, 3, 30); // Quiet hours (00:00-08:00).
      await telegram.sendInteractive('💡 **Previous proactive**', proactive: true);
      expect(telegram.lastSentProactive, isTrue);
      tgCalls.clear();
      runningWorkers = 2;
      assistantBusy = true;
      insertFinishedWorker(now.subtract(const Duration(minutes: 5)));
      store.addMessage('user', 'just talked', ts: now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch);
      usage.shown = const []; // Weekly limits not green.

      // Automatic check must stay blocked at 0 tokens.
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.disabled);
      expect(generateCalls, isEmpty);

      // Manual triggerNow() bypasses all automatic gates, persists proposals, and sends to Telegram.
      final emitted = <List<ProactiveProposal>>[];
      final sub = store.proactiveProposalsChanges.listen(emitted.add);
      addTearDown(sub.cancel);

      final res = await proactive.triggerNow();
      expect(res.blockedBy, isNull);
      expect(res.didSend, isTrue);
      expect(res.sent, hasLength(2));
      expect(generateCalls, hasLength(1));
      expect(store.listPendingProactiveProposals(), hasLength(2));

      final sentMsgs = [for (final (m, b) in tgCalls) if (m == 'sendMessage') b];
      expect(sentMsgs, hasLength(2));
      expect(res.sent[0].telegramMessageId, isNotNull);
      expect(res.sent[1].telegramMessageId, isNotNull);
      await Future<void>.delayed(Duration.zero);
      expect(emitted.last, hasLength(2));
    });

    test('persists proposals for Minerva UI even when Telegram is unconfigured or null', () async {
      addProject('alpha', status: 'Pending task.');
      final offlineTg = Telegram(
        token: () => null,
        chatId: () => null,
        dir: '${tmp.path}/telegram-off',
        onMessage: (_) {},
      );
      addTearDown(offlineTg.close);

      for (final tg in [offlineTg, null]) {
        var calls = 0;
        final p = TelegramProactive(
          store: store,
          projects: projects,
          todos: todos,
          telegram: tg,
          usage: usage,
          runningWorkersCount: () => 0,
          isAssistantBusy: () => false,
          isEnabled: () => false,
          projectsBoard: fakeBoard,
          generate: (_, _) async {
            calls++;
            return jsonEncode([
              {
                'title': tg == null ? 'Sin Telegram' : 'Telegram sin token',
                'project': 'alpha',
                'why': 'Sigue funcionando en la UI.',
                'prompt': 'Haz la tarea.',
              },
            ]);
          },
          startWorker: (_, _, {cwd, origin}) async => 1,
          clock: () => now,
        );
        addTearDown(p.dispose);

        final res = await p.triggerNow();
        expect(calls, 1);
        expect(res.didSend, isTrue);
        expect(res.sent, hasLength(1));
        expect(res.sent.single.telegramMessageId, isNull);
      }
      expect(store.listPendingProactiveProposals(), hasLength(2));
    });

    test('updates generating notifier and prevents concurrent double-trigger', () async {
      addProject('alpha', status: 'Work to do.');
      final gate = Completer<String?>();
      generateImpl = (_, _) => gate.future;

      final states = <bool>[];
      proactive.generating.addListener(() => states.add(proactive.isGenerating));

      final first = proactive.triggerNow();
      expect(proactive.isGenerating, isTrue);
      expect(states, [true]);

      // Second concurrent trigger is ignored while generating.
      final second = await proactive.triggerNow();
      expect(second.blockedBy, ProactiveBlockReason.assistantBusy);
      expect(generateCalls, hasLength(1));

      gate.complete(jsonEncode([
        {'title': 'Una sola vez', 'project': 'alpha', 'why': 'Evita duplicados.', 'prompt': 'Hazlo.'},
      ]));
      final res = await first;
      expect(res.didSend, isTrue);
      expect(proactive.isGenerating, isFalse);
      expect(states, [true, false]);
      expect(generateCalls, hasLength(1));
    });

    test('skips at 0 tokens when there are no projects and no open to-dos', () async {
      final res = await proactive.triggerNow();
      expect(res.skippedNoContext, isTrue);
      expect(res.sent, isEmpty);
      expect(generateCalls, isEmpty);
      expect(proactive.isGenerating, isFalse);
      expect(proactive.activeGeneratingProject, isNull);
    });

    test(
        'triggerNow(project:) reads ONLY that project, omits other projects and generic todos, and strictly filters suggestions to that project',
        () async {
      addProject(
        'alpha',
        readme: '# Alpha\nAlpha README detail unique-alpha-readme.',
        status: 'Alpha STATUS next step unique-alpha-status.',
      );
      store.setProjectStatus('alpha', 'Alpha live status');
      store.setProjectStats('alpha', 'Alpha stats 99%');
      addProject(
        'beta',
        readme: '# Beta\nBeta README secret-beta-readme.',
        status: 'Beta STATUS secret-beta-status.',
      );
      store.setProjectStatus('beta', 'Beta live status');
      store.setProjectStats('beta', 'Beta stats 42%');
      todos.add('Generic todo secret-generic-todo', project: '');
      todos.add('Alpha pending todo unique-alpha-todo', project: 'alpha');
      todos.add('Beta pending todo secret-beta-todo', project: 'beta');

      // Existing recent proposals across both projects: only alpha's should appear in the scoped prompt.
      store.addProactiveProposal(
        title: 'Old alpha task',
        project: 'alpha',
        why: 'Prior alpha work',
        prompt: 'Old alpha prompt',
        createdAt: now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
      );
      store.addProactiveProposal(
        title: 'Old beta task',
        project: 'beta',
        why: 'Prior beta work',
        prompt: 'Old beta prompt',
        createdAt: now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
      );

      // Model tries to sneak in another project, a generic item, and 5 valid alpha items (mixed case).
      generateImpl = (_, _) async => jsonEncode([
            {
              'title': 'Tarea intrusa de beta',
              'project': 'beta',
              'why': 'No debería pasar el filtro.',
              'prompt': 'Ignorar beta.',
            },
            {
              'title': 'Tarea genérica intrusa',
              'project': '',
              'why': 'No debería pasar el filtro.',
              'prompt': 'Ignorar genérica.',
            },
            {
              'title': 'Alpha tarea 1',
              'project': 'Alpha',
              'why': 'Motivo 1',
              'prompt': 'Prompt 1',
            },
            {
              'title': 'Alpha tarea 2',
              'project': 'alpha',
              'why': 'Motivo 2',
              'prompt': 'Prompt 2',
            },
            {
              'title': 'Alpha tarea 3',
              'project': 'ALPHA',
              'why': 'Motivo 3',
              'prompt': 'Prompt 3',
            },
            {
              'title': 'Alpha tarea 4',
              'project': 'alpha',
              'why': 'Motivo 4',
              'prompt': 'Prompt 4',
            },
            {
              'title': 'Alpha tarea 5 excedente',
              'project': 'alpha',
              'why': 'Motivo 5',
              'prompt': 'Prompt 5',
            },
          ]);

      // Pass mixed case to verify canonical normalization.
      final res = await proactive.triggerNow(project: '  Alpha  ');
      expect(res.blockedBy, isNull);
      expect(res.didSend, isTrue);
      expect(generateCalls, hasLength(1));

      final (sysPrompt, userPrompt) = generateCalls.single;
      // System prompt explicitly targets ONLY alpha.
      expect(sysPrompt, contains('"alpha"'));
      expect(sysPrompt, contains('Do NOT suggest generic tasks or tasks for any other project'));

      // User prompt includes ONLY alpha's docs, status, stats, todos, and recent proposals.
      expect(userPrompt, contains('### alpha'));
      expect(userPrompt, contains('unique-alpha-readme'));
      expect(userPrompt, contains('unique-alpha-status'));
      expect(userPrompt, contains('Alpha live status'));
      expect(userPrompt, contains('Alpha stats 99%'));
      expect(userPrompt, contains('unique-alpha-todo'));
      expect(userPrompt, contains('Old alpha task'));

      // User prompt strictly omits beta and generic todos.
      expect(userPrompt, isNot(contains('### beta')));
      expect(userPrompt, isNot(contains('secret-beta-readme')));
      expect(userPrompt, isNot(contains('secret-beta-status')));
      expect(userPrompt, isNot(contains('secret-beta-todo')));
      expect(userPrompt, isNot(contains('secret-generic-todo')));
      expect(userPrompt, isNot(contains('Old beta task')));

      // Strictly 4 suggestions kept, all normalized to canonical 'alpha'.
      expect(res.sent, hasLength(4));
      expect(res.sent.map((p) => p.project).toSet(), {'alpha'});
      expect(res.sent.map((p) => p.title).toList(), [
        'Alpha tarea 1',
        'Alpha tarea 2',
        'Alpha tarea 3',
        'Alpha tarea 4',
      ]);

      // Also sent to Telegram when reachable.
      final sentMsgs = [for (final (m, b) in tgCalls) if (m == 'sendMessage') b];
      expect(sentMsgs, hasLength(4));
    });

    test('triggerNow(project:) exposes generatingProject while running and skips unknown projects at 0 tokens',
        () async {
      addProject('alpha', status: 'Work to do.');
      final unknown = await proactive.triggerNow(project: 'does-not-exist');
      expect(unknown.skippedNoContext, isTrue);
      expect(unknown.sent, isEmpty);
      expect(generateCalls, isEmpty);
      expect(proactive.isGenerating, isFalse);
      expect(proactive.activeGeneratingProject, isNull);

      final gate = Completer<String?>();
      generateImpl = (_, _) => gate.future;
      final projStates = <String?>[];
      proactive.generatingProject.addListener(() => projStates.add(proactive.activeGeneratingProject));

      final fut = proactive.triggerNow(project: 'ALPHA');
      expect(proactive.isGenerating, isTrue);
      expect(proactive.activeGeneratingProject, 'alpha');

      // Concurrent trigger for another or same project is blocked while running.
      final dup = await proactive.triggerNow(project: 'alpha');
      expect(dup.blockedBy, ProactiveBlockReason.assistantBusy);

      gate.complete(jsonEncode([
        {'title': 'Solo alpha', 'project': 'alpha', 'why': 'Razón', 'prompt': 'Hazlo'},
      ]));
      final res = await fut;
      expect(res.sent, hasLength(1));
      expect(proactive.isGenerating, isFalse);
      expect(proactive.activeGeneratingProject, isNull);
      expect(projStates, ['alpha', null]);
    });
  });

  group('callback_query launch flow & duplicate prevention', () {
    setUp(() {
      addProject('alpha', status: 'Next: fix flaky test.');
      usage.shown = greenWeeklyUsage(now);
    });

    test('clicking launch answers callback, updates button to launched, starts worker, and blocks duplicates', () async {
      final res = await proactive.checkAndSuggest();
      expect(res.sent, hasLength(2));
      final first = res.sent.first;
      tgCalls.clear();

      // First click launches the worker in the right project folder.
      final handled = await proactive.handleCallbackQuery(TelegramCallbackQuery(
        id: 'cb-1',
        data: '${TelegramProactive.launchPrefix}${first.id}',
        messageId: first.telegramMessageId,
      ));
      expect(handled, isTrue);
      expect(launchedWorkers, hasLength(1));
      expect(launchedWorkers.single.title, first.title);
      expect(launchedWorkers.single.task, first.prompt);
      expect(launchedWorkers.single.cwd, '${projects.dir}/alpha');
      expect(launchedWorkers.single.origin, contains('#${first.id}'));

      final updated = store.proactiveProposalById(first.id)!;
      expect(updated.isLaunched, isTrue);
      expect(updated.workerId, 701);
      expect(updated.launchedAt, isNotNull);

      final answers = [for (final (m, b) in tgCalls) if (m == 'answerCallbackQuery') b];
      expect(answers, hasLength(1));
      expect(answers.single['callback_query_id'], 'cb-1');
      expect(answers.single['text'], contains('701'));

      final edits = [for (final (m, b) in tgCalls) if (m == 'editMessageReplyMarkup') b];
      expect(edits, hasLength(1));
      expect(edits.single['message_id'], first.telegramMessageId);
      final btn = ((edits.single['reply_markup'] as Map)['inline_keyboard'] as List).single[0] as Map;
      expect(btn['text'], '✅ Lanzada');
      expect(btn['callback_data'], '${TelegramProactive.donePrefix}${first.id}');

      // Rapid duplicate click on the original launch callback_data does NOT launch a second worker.
      tgCalls.clear();
      await proactive.handleCallbackQuery(TelegramCallbackQuery(
        id: 'cb-2',
        data: '${TelegramProactive.launchPrefix}${first.id}',
        messageId: first.telegramMessageId,
      ));
      expect(launchedWorkers, hasLength(1));
      final dupAnswers = [for (final (m, b) in tgCalls) if (m == 'answerCallbackQuery') b];
      expect(dupAnswers.single['text'], 'Ya lanzada');

      // Clicking the updated ✅ Lanzada button also does NOT launch a second worker.
      tgCalls.clear();
      await proactive.handleCallbackQuery(TelegramCallbackQuery(
        id: 'cb-3',
        data: '${TelegramProactive.donePrefix}${first.id}',
        messageId: first.telegramMessageId,
      ));
      expect(launchedWorkers, hasLength(1));
      expect(
        [for (final (m, b) in tgCalls) if (m == 'answerCallbackQuery') b].single['text'],
        'Ya lanzada',
      );
    });

    test('concurrent double-click only starts one worker (atomic SQLite claim)', () async {
      final res = await proactive.checkAndSuggest();
      final first = res.sent.first;
      final gate = Completer<int>();
      startWorkerImpl = (_, _, {cwd, origin}) => gate.future;

      final f1 = proactive.handleCallbackQuery(TelegramCallbackQuery(
        id: 'cb-a',
        data: '${TelegramProactive.launchPrefix}${first.id}',
        messageId: first.telegramMessageId,
      ));
      final f2 = proactive.handleCallbackQuery(TelegramCallbackQuery(
        id: 'cb-b',
        data: '${TelegramProactive.launchPrefix}${first.id}',
        messageId: first.telegramMessageId,
      ));
      gate.complete(999);
      await Future.wait([f1, f2]);

      expect(launchedWorkers, hasLength(1));
      expect(store.proactiveProposalById(first.id)!.workerId, 999);
    });

    test('reverts proposal to pending and alerts user if startWorker fails', () async {
      final res = await proactive.checkAndSuggest();
      final first = res.sent.first;
      startWorkerImpl = (_, _, {cwd, origin}) async => throw StateError('boom');
      tgCalls.clear();

      await proactive.handleCallbackQuery(TelegramCallbackQuery(
        id: 'cb-err',
        data: '${TelegramProactive.launchPrefix}${first.id}',
        messageId: first.telegramMessageId,
      ));
      expect(store.proactiveProposalById(first.id)!.isPending, isTrue);
      final ans = [for (final (m, b) in tgCalls) if (m == 'answerCallbackQuery') b].single;
      expect(ans['show_alert'], isTrue);
    });

    test('end-to-end Telegram getUpdates polls callback_query, clears proactive flag, and rejects strangers', () async {
      final proposalId = store.addProactiveProposal(
        title: 'Arreglar tests',
        project: 'alpha',
        why: 'Hay un test roto.',
        prompt: 'Arregla el test roto en alpha.',
      );
      store.setProactiveProposalMessageId(proposalId, 555);

      var polls = 0;
      final apiCalls = <(String, Map<String, dynamic>)>[];
      final pollClient = MockClient((req) async {
        final method = req.url.pathSegments.last;
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        apiCalls.add((method, body));
        if (method == 'getUpdates') {
          if (polls++ > 0) return Completer<http.Response>().future;
          return http.Response(
            jsonEncode({
              'ok': true,
              'result': [
                // Stranger callback_query: must be silently ignored.
                {
                  'update_id': 1,
                  'callback_query': {
                    'id': 'cb-stranger',
                    'from': {'id': 999},
                    'data': '${TelegramProactive.launchPrefix}$proposalId',
                    'message': {
                      'message_id': 555,
                      'chat': {'id': 999, 'type': 'private'},
                    },
                  },
                },
                // Group chat callback_query: must be silently ignored.
                {
                  'update_id': 2,
                  'callback_query': {
                    'id': 'cb-group',
                    'from': {'id': 42},
                    'data': '${TelegramProactive.launchPrefix}$proposalId',
                    'message': {
                      'message_id': 555,
                      'chat': {'id': 42, 'type': 'group'},
                    },
                  },
                },
                // Real user private chat callback_query: must launch the worker.
                {
                  'update_id': 3,
                  'callback_query': {
                    'id': 'cb-real',
                    'from': {'id': 42},
                    'data': '${TelegramProactive.launchPrefix}$proposalId',
                    'message': {
                      'message_id': 555,
                      'chat': {'id': 42, 'type': 'private'},
                    },
                  },
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'ok': true, 'result': true}), 200);
      });

      late TelegramProactive wiredProactive;
      final pollingBot = Telegram(
        token: () => 'TEST-TOKEN',
        chatId: () => 42,
        dir: '${tmp.path}/telegram-poll',
        lastSentProactive: true,
        onMessage: (_) {},
        onCallbackQuery: (q) => wiredProactive.handleCallbackQuery(q),
        api: 'https://api.test',
        client: () => pollClient,
      );
      wiredProactive = TelegramProactive(
        store: store,
        projects: projects,
        todos: todos,
        telegram: pollingBot,
        usage: usage,
        runningWorkersCount: () => 0,
        isAssistantBusy: () => false,
        isEnabled: () => true,
        projectsBoard: fakeBoard,
        generate: (_, _) async => '[]',
        startWorker: (title, task, {cwd, origin}) async {
          launchedWorkers.add((title: title, task: task, cwd: cwd, origin: origin));
          return 888;
        },
        clock: () => now,
      );

      pollingBot.start();
      await Future<void>.delayed(const Duration(milliseconds: 120));

      final getUpdates = apiCalls.firstWhere((c) => c.$1 == 'getUpdates').$2;
      expect(getUpdates['allowed_updates'], ['message', 'callback_query']);
      expect(pollingBot.lastSentProactive, isFalse);
      expect(launchedWorkers, hasLength(1));
      expect(launchedWorkers.single.title, 'Arreglar tests');
      expect(launchedWorkers.single.cwd, '${projects.dir}/alpha');

      final answeredIds = [
        for (final (m, b) in apiCalls)
          if (m == 'answerCallbackQuery') b['callback_query_id'],
      ];
      expect(answeredIds, ['cb-real']);

      wiredProactive.dispose();
      await pollingBot.close();
    });
  });

  group('parseSuggestions', () {
    test('parses fenced JSON, normalizes project names, deduplicates titles, and caps at 4', () {
      const raw = '''
Aquí tienes las recomendaciones:
```json
[
  {"title": "  Revisar   CI  ", "project": "ALPHA", "why": "Falla el build.", "prompt": "Arregla CI."},
  {"title": "revisar ci", "project": "alpha", "why": "Duplicado.", "prompt": "Duplicado."},
  {"title": "Limpiar docs", "project": "unknown-proj", "why": "Hay enlaces rotos.", "prompt": "Revisa enlaces."},
  {"title": "Inválida sin prompt", "project": "alpha", "why": "Falta prompt", "prompt": ""},
  {"title": "T3", "project": "", "why": "W3", "prompt": "P3"},
  {"title": "T4", "project": "beta", "why": "W4", "prompt": "P4"},
  {"title": "T5", "project": "beta", "why": "W5", "prompt": "P5"}
]
```
''';
      final parsed = TelegramProactive.parseSuggestions(raw, knownProjects: const ['alpha', 'Beta']);
      expect(parsed, hasLength(4));
      expect(parsed[0].title, 'Revisar CI');
      expect(parsed[0].project, 'alpha');
      expect(parsed[1].title, 'Limpiar docs');
      expect(parsed[1].project, '', reason: 'unknown project falls back to generic');
      expect(parsed[2].title, 'T3');
      expect(parsed[3].title, 'T4');
      expect(parsed[3].project, 'Beta');
    });

    test('returns empty list on malformed output', () {
      expect(TelegramProactive.parseSuggestions('not json at all', knownProjects: const []), isEmpty);
      expect(TelegramProactive.parseSuggestions('[]', knownProjects: const []), isEmpty);
    });
  });

  group('Store pending/dismiss & reactive stream', () {
    test('listPendingProactiveProposals caps at 4, excludes launched/dismissed, and emits changes', () async {
      final emitted = <List<int>>[];
      final sub = store.proactiveProposalsChanges.listen((items) {
        emitted.add([for (final p in items) p.id]);
      });
      addTearDown(sub.cancel);

      final ids = <int>[];
      for (var i = 1; i <= 5; i++) {
        ids.add(store.addProactiveProposal(
          title: 'Task $i',
          project: i.isEven ? 'alpha' : '',
          why: 'Reason $i',
          prompt: 'Prompt $i',
          createdAt: 1000,
        ));
      }

      // Limit 4 preserves batch order.
      final pending = store.listPendingProactiveProposals();
      expect(pending.map((p) => p.id).toList(), ids.take(4).toList());

      // Dismiss #2 -> immediately excluded and replaced by #5 in the top-4 window.
      expect(store.dismissProactiveProposal(ids[1]), isTrue);
      expect(store.dismissProactiveProposal(ids[1]), isFalse, reason: 'already dismissed');
      expect(store.proactiveProposalById(ids[1])!.isDismissed, isTrue);
      expect(store.listPendingProactiveProposals().map((p) => p.id).toList(), [ids[0], ids[2], ids[3], ids[4]]);

      // Claim & launch #1 -> excluded from pending.
      expect(store.claimProactiveProposal(ids[0]), isTrue);
      expect(store.listPendingProactiveProposals().map((p) => p.id).toList(), [ids[2], ids[3], ids[4]]);
      store.markProactiveProposalLaunched(ids[0], workerId: 55, launchedAt: 2000);
      expect(store.dismissProactiveProposal(ids[0]), isFalse, reason: 'launched cannot be dismissed');

      // Claim & revert #3 -> disappears during launching and reappears on revert.
      expect(store.claimProactiveProposal(ids[2]), isTrue);
      expect(store.listPendingProactiveProposals().map((p) => p.id).toList(), [ids[3], ids[4]]);
      store.revertProactiveProposalPending(ids[2]);
      expect(store.listPendingProactiveProposals().map((p) => p.id).toList(), [ids[2], ids[3], ids[4]]);

      await Future<void>.delayed(Duration.zero);
      expect(emitted.length, greaterThanOrEqualTo(9));
      expect(emitted.last, [ids[2], ids[3], ids[4]]);
    });
  });

  group('UI launchProposal and dismissProposal sync with Telegram', () {
    test('launchProposal launches worker, marks launched, edits Telegram button, and prevents double launch', () async {
      addProject('alpha');
      final id = store.addProactiveProposal(
        title: 'Auditar caché',
        project: 'alpha',
        why: 'Evita fugas en sesiones largas.',
        prompt: 'Revisa el ciclo de vida de la caché en alpha.',
        createdAt: now.millisecondsSinceEpoch,
      );
      store.setProactiveProposalMessageId(id, 777);

      final wid = await proactive.launchProposal(id);
      expect(wid, 701);
      expect(launchedWorkers, hasLength(1));
      expect(launchedWorkers.single.title, 'Auditar caché');
      expect(launchedWorkers.single.cwd, '${projects.dir}/alpha');
      expect(store.proactiveProposalById(id)!.isLaunched, isTrue);
      expect(store.listPendingProactiveProposals(), isEmpty);

      final edits = [for (final (m, b) in tgCalls) if (m == 'editMessageReplyMarkup') b];
      expect(edits, hasLength(1));
      expect(edits.single['message_id'], 777);
      final btn = (((edits.single['reply_markup'] as Map)['inline_keyboard'] as List).first as List).first as Map;
      expect(btn['text'], '✅ Lanzada');

      // Second launch attempt is a no-op.
      expect(await proactive.launchProposal(id), isNull);
      expect(launchedWorkers, hasLength(1));
    });

    test('launchProposal reverts to pending when project folder is missing or worker throws', () async {
      final missingId = store.addProactiveProposal(
        title: 'Proyecto borrado',
        project: 'gone',
        why: 'No existe.',
        prompt: 'Haz algo.',
        createdAt: now.millisecondsSinceEpoch,
      );
      expect(await proactive.launchProposal(missingId), isNull);
      expect(store.proactiveProposalById(missingId)!.isPending, isTrue);

      addProject('alpha');
      final errId = store.addProactiveProposal(
        title: 'Falla al arrancar',
        project: 'alpha',
        why: 'Error simulado.',
        prompt: 'Ejecuta.',
        createdAt: now.millisecondsSinceEpoch,
      );
      startWorkerImpl = (_, _, {cwd, origin}) async => throw StateError('boom');
      expect(await proactive.launchProposal(errId), isNull);
      expect(store.proactiveProposalById(errId)!.isPending, isTrue);
    });

    test('dismissProposal marks dismissed without launching; stale Telegram click clears keyboard instead of launching', () async {
      addProject('alpha');
      final id = store.addProactiveProposal(
        title: 'Tarea descartada',
        project: 'alpha',
        why: 'Ya no hace falta.',
        prompt: 'No debería ejecutarse.',
        createdAt: now.millisecondsSinceEpoch,
      );
      store.setProactiveProposalMessageId(id, 888);

      expect(proactive.dismissProposal(id), isTrue);
      expect(store.proactiveProposalById(id)!.isDismissed, isTrue);
      expect(store.listPendingProactiveProposals(), isEmpty);
      expect(launchedWorkers, isEmpty);

      // If user later taps the stale Telegram inline button, it must NOT launch or claim "✅ Lanzada".
      final handled = await proactive.handleCallbackQuery(
        TelegramCallbackQuery(id: 'cb-stale', data: 'proactive:launch:$id', messageId: 888),
      );
      expect(handled, isTrue);
      expect(launchedWorkers, isEmpty);
      final answer = tgCalls.firstWhere((c) => c.$1 == 'answerCallbackQuery').$2;
      expect(answer['text'], strings.proactiveNotFound);
      final edit = tgCalls.firstWhere((c) => c.$1 == 'editMessageReplyMarkup').$2;
      expect((edit['reply_markup'] as Map)['inline_keyboard'], isEmpty);
    });
  });

  group('Remote sync (SentProjects & PhoneHost)', () {
    test('SentProjects round-trips proposals and supports optimistic local removal', () {
      final p1 = ProactiveProposal(
        id: 10,
        title: 'Añadir cobertura',
        project: 'alpha',
        why: 'Faltan tests en módulo de red.',
        prompt: 'Prompt completo con pasos concretos para el worker.',
        status: 'pending',
        createdAt: DateTime(2026, 12, 18, 9, 0),
      );
      final p2 = ProactiveProposal(
        id: 11,
        title: 'Limpiar docs',
        project: '',
        why: 'Hay secciones obsoletas.',
        prompt: 'Revisa README.',
        status: 'pending',
        createdAt: DateTime(2026, 12, 18, 9, 1),
      );

      final wire = jsonDecode(jsonEncode(
        SentProjects.message(const [], const [], proposals: [p1, p2]),
      )) as Map<String, dynamic>;
      expect((wire['proposals'] as List), hasLength(2));

      final sent = SentProjects()..apply(wire);
      expect(sent.proposals, hasLength(2));
      expect(sent.proposals.first.id, 10);
      expect(sent.proposals.first.project, 'alpha');
      expect(sent.proposals.first.why, 'Faltan tests en módulo de red.');
      expect(sent.proposals.first.prompt, 'Prompt completo con pasos concretos para el worker.');
      expect(sent.proposals.last.project, '');
      expect(sent.proposals.last.prompt, 'Revisa README.');

      // Backwards-compatible when an older desktop omits prompt.
      final legacy = SentProjects.proposalFromJson({
        'id': 12,
        'title': 'Sin prompt',
        'why': 'Motivo breve.',
        'created_at': 1000,
      });
      expect(legacy, isNotNull);
      expect(legacy!.prompt, '');

      sent.removeProposalLocal(10);
      expect(sent.proposals.map((p) => p.id).toList(), [11]);

      sent.clear();
      expect(sent.proposals, isEmpty);
    });

    test('PhoneHost dispatches proactive_launch, proactive_dismiss, and proactive_trigger (global & project-scoped)',
        () async {
      final host = PhoneHost(
        relay: 'wss://example.invalid',
        key: 'k' * 43,
        playRate: 24000,
        log: DisplayLog(),
      );
      addTearDown(host.close);
      final launched = <int>[];
      final dismissed = <int>[];
      final triggered = <String?>[];
      host
        ..onProactiveLaunch = launched.add
        ..onProactiveDismiss = dismissed.add
        ..onProactiveTrigger = triggered.add;

      host.handleMessage({'t': 'hello', 'w': 390, 'h': 844, 'platform': 'android'});
      host.handleMessage({'t': 'proactive_launch', 'id': 42});
      host.handleMessage({'t': 'proactive_dismiss', 'id': 43});
      host.handleMessage({'t': 'proactive_trigger'});
      host.handleMessage({'t': 'proactive_trigger', 'project': '  alpha  '});
      host.handleMessage({'t': 'proactive_trigger', 'project': '   '});

      expect(launched, [42]);
      expect(dismissed, [43]);
      expect(triggered, [null, 'alpha', null]);
    });

    test(
        'RemoteAssistant sends proactive_trigger (global & project-scoped), prevents double triggers, and syncs state',
        () async {
      final remote = RemoteAssistant(relay: 'wss://example.invalid', key: 'r' * 43);
      addTearDown(remote.dispose);
      final sent = <Map<String, Object?>>[];
      remote.onSendForTest = sent.add;

      // Before host ready: ignored.
      await remote.triggerProactiveNow(project: 'alpha');
      expect(sent, isEmpty);
      expect(remote.generatingProactive.value, isFalse);
      expect(remote.generatingProactiveProject.value, isNull);

      remote.handleMessage({'t': 'hello'});
      await remote.triggerProactiveNow();
      expect(remote.generatingProactive.value, isTrue);
      expect(remote.generatingProactiveProject.value, isNull);
      expect(sent, [{'t': 'proactive_trigger'}]);

      // Duplicate tap (global or project-scoped) while generating is ignored.
      await remote.triggerProactiveNow(project: 'alpha');
      expect(sent, hasLength(1));

      // Desktop confirms generating -> false when finished.
      remote.handleMessage({'t': 'state', 'mode': 'idle', 'proactive_generating': true});
      expect(remote.generatingProactive.value, isTrue);
      remote.handleMessage({'t': 'state', 'mode': 'idle', 'proactive_generating': false});
      expect(remote.generatingProactive.value, isFalse);
      expect(remote.generatingProactiveProject.value, isNull);

      // Project-scoped trigger sends project field and tracks generatingProactiveProject.
      await remote.triggerProactiveNow(project: 'alpha');
      expect(remote.generatingProactive.value, isTrue);
      expect(remote.generatingProactiveProject.value, 'alpha');
      expect(sent.last, {'t': 'proactive_trigger', 'project': 'alpha'});

      // Desktop confirms generating state with canonical project name and clears both on finish.
      remote.handleMessage({
        't': 'state',
        'mode': 'idle',
        'proactive_generating': true,
        'proactive_generating_project': 'alpha',
      });
      expect(remote.generatingProactive.value, isTrue);
      expect(remote.generatingProactiveProject.value, 'alpha');

      remote.handleMessage({
        't': 'state',
        'mode': 'idle',
        'proactive_generating': false,
        'proactive_generating_project': null,
      });
      expect(remote.generatingProactive.value, isFalse);
      expect(remote.generatingProactiveProject.value, isNull);
    });
  });
}
