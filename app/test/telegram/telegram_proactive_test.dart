import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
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
  late List<(String system, String user)> generateCalls;
  late List<({String title, String task, String? cwd, String? origin})> launchedWorkers;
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
    final viewsByProject = store.pendingProjectViewsByProject();
    return [
      for (final p in projects.list().take(limit))
        ProjectInfo(
          name: p.name,
          summary: p.summary,
          status: store.projectStatus(p.name) ?? p.summary,
          stats: store.projectStatsFor(p.name),
          todos: openByProject[p.name.toLowerCase()] ?? const [],
          pendingViews: viewsByProject[p.name.toLowerCase()] ?? const [],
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
    generateCalls = [];
    launchedWorkers = [];
    generateImpl = null;
    startWorkerImpl = null;

    proactive = TelegramProactive(
      store: store,
      projects: projects,
      todos: todos,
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
    store.close();
    tmp.deleteSync(recursive: true);
  });

  group('trigger eligibility (0 tokens when blocked; strictly in-app, never Telegram)', () {
    setUp(() {
      addProject('alpha', status: 'Pending: regression tests for checkout.');
      usage.shown = greenWeeklyUsage(now);
      insertFinishedWorker(now.subtract(const Duration(hours: 2)));
      store.addMessage('user', 'hola', ts: now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch);
    });

    test('fires without Telegram when idle >= 1 h, limits green, no pending proposals, active hours; blocks repeats until cleared',
        () async {
      addProject('beta', readme: '# Beta\nApp project');
      todos.add('Auditar rendimiento', project: 'beta');
      todos.add('Comprar cable USB-C');
      store.addProjectView(
        project: 'alpha',
        title: 'Informe semanal',
        summary: 'Métricas de checkout listas',
        view: {'title': 'Informe semanal', 'body': [{'type': 'text', 'text': 'Todo verde'}]},
      );

      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, isNull);
      expect(res.didSend, isTrue);
      expect(res.sent, hasLength(2));
      expect(generateCalls, hasLength(1));

      // Context passed to LLM includes STATUS.md, README.md, pending views, project todos, and generic todos.
      final userPrompt = generateCalls.single.$2;
      expect(userPrompt, contains('STATUS.md:'));
      expect(userPrompt, contains('Pending: regression tests for checkout.'));
      expect(userPrompt, contains('Métricas de checkout listas'));
      expect(userPrompt, contains('Auditar rendimiento'));
      expect(userPrompt, contains('Comprar cable USB-C'));

      // Persisted locally for Minerva UI ONLY (never sent to Telegram -> telegramMessageId is always null).
      expect(res.sent[0].project, 'alpha');
      expect(res.sent[1].project, 'beta', reason: 'project name normalized to canonical folder spelling');
      expect(res.sent[0].telegramMessageId, isNull);
      expect(res.sent[1].telegramMessageId, isNull);
      expect(store.hasPendingProactiveProposals(), isTrue);

      // Subsequent automatic check is immediately blocked at 0 tokens by local pendingProposals guard!
      now = now.add(const Duration(hours: 3));
      usage.shown = greenWeeklyUsage(now);
      final second = await proactive.checkAndSuggest();
      expect(second.blockedBy, ProactiveBlockReason.pendingProposals);
      expect(generateCalls, hasLength(1), reason: 'pendingProposals guard must spend 0 tokens');

      // Dismissing only 1 of 2 keeps the local guard active.
      expect(proactive.dismissProposal(res.sent[0].id), isTrue);
      now = now.add(const Duration(hours: 2));
      usage.shown = greenWeeklyUsage(now);
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.pendingProposals);
      expect(generateCalls, hasLength(1));

      // Launching or dismissing the remaining proposal clears the guard, and waits 1 h after interaction.
      expect(proactive.dismissProposal(res.sent[1].id), isTrue);
      expect(store.hasPendingProactiveProposals(), isFalse);
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.recentUserMessage);

      // After 1 h idle with no pending proposals, automatic generation is eligible again.
      now = now.add(const Duration(hours: 1));
      usage.shown = greenWeeklyUsage(now);
      final third = await proactive.checkAndSuggest();
      expect(third.blockedBy, isNull);
      expect(third.didSend, isTrue);
      expect(generateCalls, hasLength(2));
    });

    test('caps suggestions to at most 4 proposals', () async {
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
      expect(res.sent.every((p) => p.telegramMessageId == null), isTrue);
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
      usage.shown = const [];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      usage.shown = [
        ProviderUsage(
          BrainProvider.claude,
          [UsageWindow(kind: UsageKind.session, used: 10, resetsAt: now.add(const Duration(hours: 3)))],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      usage.shown = [
        ProviderUsage(
          BrainProvider.claude,
          [UsageWindow(kind: UsageKind.week, used: 45, resetsAt: now.add(const Duration(days: 3, hours: 12)))],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

      usage.shown = [
        ...greenWeeklyUsage(now, provider: BrainProvider.antigravity),
        ProviderUsage(
          BrainProvider.claude,
          [UsageWindow(kind: UsageKind.week, used: 80, resetsAt: now.add(const Duration(days: 3)))],
          readAt: now,
        ),
      ];
      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.limitsNotGreen);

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

    test('aborts without persisting if a worker starts while generation is in flight', () async {
      generateImpl = (_, _) async {
        runningWorkers = 1;
        return jsonEncode([
          {'title': 'Tarea tardía', 'project': 'alpha', 'why': 'Motivo', 'prompt': 'Hazlo'},
        ]);
      };

      final res = await proactive.checkAndSuggest();
      expect(res.blockedBy, ProactiveBlockReason.workerRunning);
      expect(res.sent, isEmpty);
      expect(store.hasPendingProactiveProposals(), isFalse);
    });
  });

  group('manual triggerNow()', () {
    test('fires immediately ignoring toggle, quiet hours, idle wait, pendingProposals, busy/workers, limits and cooldown',
        () async {
      addProject('alpha', status: 'Next: ship feature.');
      addProject('beta', readme: '# Beta\nSecond project.');

      // Activate EVERY automatic block simultaneously, including an existing pending proposal.
      enabled = false;
      now = DateTime(2026, 12, 18, 3, 30);
      store.addProactiveProposal(
        title: 'Existing pending',
        project: 'alpha',
        why: 'Waiting',
        prompt: 'Do existing',
        createdAt: now.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
      );
      runningWorkers = 2;
      assistantBusy = true;
      insertFinishedWorker(now.subtract(const Duration(minutes: 5)));
      store.addMessage('user', 'just talked', ts: now.subtract(const Duration(minutes: 2)).millisecondsSinceEpoch);
      usage.shown = const [];

      expect((await proactive.checkAndSuggest()).blockedBy, ProactiveBlockReason.disabled);
      expect(generateCalls, isEmpty);

      final emitted = <List<ProactiveProposal>>[];
      final sub = store.proactiveProposalsChanges.listen(emitted.add);
      addTearDown(sub.cancel);

      final res = await proactive.triggerNow();
      expect(res.blockedBy, isNull);
      expect(res.didSend, isTrue);
      expect(res.sent, hasLength(2));
      expect(generateCalls, hasLength(1));
      expect(res.sent.every((p) => p.telegramMessageId == null), isTrue);
      expect(store.listPendingProactiveProposals(), hasLength(3));
      await Future<void>.delayed(Duration.zero);
      expect(emitted.last, hasLength(3));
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

      generateImpl = (_, _) async => jsonEncode([
            {'title': 'Tarea intrusa de beta', 'project': 'beta', 'why': 'Ignorar.', 'prompt': 'Ignorar beta.'},
            {'title': 'Tarea genérica intrusa', 'project': '', 'why': 'Ignorar.', 'prompt': 'Ignorar genérica.'},
            {'title': 'Alpha tarea 1', 'project': 'Alpha', 'why': 'Motivo 1', 'prompt': 'Prompt 1'},
            {'title': 'Alpha tarea 2', 'project': 'alpha', 'why': 'Motivo 2', 'prompt': 'Prompt 2'},
            {'title': 'Alpha tarea 3', 'project': 'ALPHA', 'why': 'Motivo 3', 'prompt': 'Prompt 3'},
            {'title': 'Alpha tarea 4', 'project': 'alpha', 'why': 'Motivo 4', 'prompt': 'Prompt 4'},
            {'title': 'Alpha tarea 5 excedente', 'project': 'alpha', 'why': 'Motivo 5', 'prompt': 'Prompt 5'},
          ]);

      final res = await proactive.triggerNow(project: '  Alpha  ');
      expect(res.blockedBy, isNull);
      expect(res.didSend, isTrue);
      expect(generateCalls, hasLength(1));

      final (sysPrompt, userPrompt) = generateCalls.single;
      expect(sysPrompt, contains('ONLY the project "alpha"'));
      expect(userPrompt, contains('unique-alpha-readme'));
      expect(userPrompt, contains('unique-alpha-status'));
      expect(userPrompt, contains('Alpha live status'));
      expect(userPrompt, contains('Alpha stats 99%'));
      expect(userPrompt, contains('unique-alpha-todo'));
      expect(userPrompt, contains('Old alpha task'));

      expect(userPrompt, isNot(contains('### beta')));
      expect(userPrompt, isNot(contains('secret-beta-readme')));
      expect(userPrompt, isNot(contains('secret-beta-status')));
      expect(userPrompt, isNot(contains('secret-beta-todo')));
      expect(userPrompt, isNot(contains('secret-generic-todo')));
      expect(userPrompt, isNot(contains('Old beta task')));

      expect(res.sent, hasLength(4));
      expect(res.sent.map((p) => p.project).toSet(), {'alpha'});
      expect(res.sent.every((p) => p.telegramMessageId == null), isTrue);
      expect(res.sent.map((p) => p.title).toList(), [
        'Alpha tarea 1',
        'Alpha tarea 2',
        'Alpha tarea 3',
        'Alpha tarea 4',
      ]);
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

  group('in-app launchProposal & dismissProposal', () {
    setUp(() {
      addProject('alpha', status: 'Next: fix flaky test.');
      usage.shown = greenWeeklyUsage(now);
    });

    test('launchProposal atomically claims, starts worker in project cwd, prevents duplicates, and notifies UI stream',
        () async {
      final emitted = <List<ProactiveProposal>>[];
      final sub = store.proactiveProposalsChanges.listen(emitted.add);
      addTearDown(sub.cancel);

      final res = await proactive.checkAndSuggest();
      expect(res.sent, hasLength(2));
      final first = res.sent.first;

      final wid = await proactive.launchProposal(first.id);
      expect(wid, 701);
      expect(launchedWorkers, hasLength(1));
      expect(launchedWorkers.single.title, first.title);
      expect(launchedWorkers.single.task, first.prompt);
      expect(launchedWorkers.single.cwd, '${projects.dir}/alpha');

      final updated = store.proactiveProposalById(first.id)!;
      expect(updated.isLaunched, isTrue);
      expect(updated.workerId, 701);

      // Duplicate launch is ignored.
      expect(await proactive.launchProposal(first.id), isNull);
      expect(launchedWorkers, hasLength(1));

      await Future<void>.delayed(Duration.zero);
      expect(emitted.last.map((p) => p.id).toList(), [res.sent[1].id]);
    });

    test('concurrent double launch only starts one worker (atomic SQLite claim)', () async {
      final res = await proactive.checkAndSuggest();
      final first = res.sent.first;
      final gate = Completer<int>();
      startWorkerImpl = (_, _, {cwd, origin}) => gate.future;

      final f1 = proactive.launchProposal(first.id);
      final f2 = proactive.launchProposal(first.id);
      gate.complete(999);
      final results = await Future.wait([f1, f2]);

      expect(results.whereType<int>().toList(), [999]);
      expect(launchedWorkers, hasLength(1));
      expect(store.proactiveProposalById(first.id)!.workerId, 999);
    });

    test('reverts proposal to pending if startWorker fails', () async {
      final res = await proactive.checkAndSuggest();
      final first = res.sent.first;
      startWorkerImpl = (_, _, {cwd, origin}) async => throw StateError('boom');

      expect(await proactive.launchProposal(first.id), isNull);
      expect(store.proactiveProposalById(first.id)!.isPending, isTrue);
    });

    test('dismissProposal marks dismissed without launching worker and prevents later launch', () async {
      final res = await proactive.checkAndSuggest();
      final first = res.sent.first;

      expect(proactive.dismissProposal(first.id), isTrue);
      expect(store.proactiveProposalById(first.id)!.isDismissed, isTrue);
      expect(launchedWorkers, isEmpty);
      expect(await proactive.launchProposal(first.id), isNull);
      expect(launchedWorkers, isEmpty);
    });
  });

  group('parseSuggestions & remote sync', () {
    test('parses fenced JSON, drops incomplete items, normalizes project names, and caps at 4', () {
      const raw = '''
Aquí tienes las sugerencias:
```json
[
  {"title": "Revisar CI", "project": "ALPHA", "why": "Falló ayer.", "prompt": "Revisa el CI de alpha."},
  {"title": "Limpiar docs", "project": "desconocido", "why": "Antiguos.", "prompt": "Limpia docs."},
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
      expect(TelegramProactive.parseSuggestions('', knownProjects: const []), isEmpty);
    });

    test('SentProjects serializes and deserializes proposals including prompt and supports removeProposalLocal', () {
      final msg = SentProjects.message(
        const [],
        const [],
        proposals: [
          ProactiveProposal(
            id: 10,
            title: 'Auditar caché',
            project: 'alpha',
            why: 'La caché creció mucho esta semana.',
            prompt: 'Revisa los límites de caché y añade expiración automática.',
            status: 'pending',
            createdAt: DateTime.fromMillisecondsSinceEpoch(1000),
          ),
          ProactiveProposal(
            id: 11,
            title: 'Limpiar pendientes',
            project: '',
            why: 'Hay varios pendientes antiguos.',
            prompt: 'Ordena los pendientes.',
            status: 'pending',
            createdAt: DateTime.fromMillisecondsSinceEpoch(2000),
          ),
        ],
      );
      final sent = SentProjects()..apply(jsonDecode(jsonEncode(msg)) as Map<String, dynamic>);
      expect(sent.proposals, hasLength(2));
      expect(sent.proposals[0].prompt, 'Revisa los límites de caché y añade expiración automática.');
      expect(sent.proposals[1].project, '');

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

      await remote.triggerProactiveNow(project: 'alpha');
      expect(sent, isEmpty);
      expect(remote.generatingProactive.value, isFalse);
      expect(remote.generatingProactiveProject.value, isNull);

      remote.handleMessage({'t': 'hello'});
      await remote.triggerProactiveNow();
      expect(remote.generatingProactive.value, isTrue);
      expect(remote.generatingProactiveProject.value, isNull);
      expect(sent, [{'t': 'proactive_trigger'}]);

      await remote.triggerProactiveNow(project: 'alpha');
      expect(sent, hasLength(1));

      remote.handleMessage({'t': 'state', 'mode': 'idle', 'proactive_generating': true});
      expect(remote.generatingProactive.value, isTrue);
      remote.handleMessage({'t': 'state', 'mode': 'idle', 'proactive_generating': false});
      expect(remote.generatingProactive.value, isFalse);
      expect(remote.generatingProactiveProject.value, isNull);

      await remote.triggerProactiveNow(project: 'alpha');
      expect(remote.generatingProactive.value, isTrue);
      expect(remote.generatingProactiveProject.value, 'alpha');
      expect(sent.last, {'t': 'proactive_trigger', 'project': 'alpha'});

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

  group('product-oriented prompt & roadmap context', () {
    test('global and focused system prompts prioritize product milestones and forbid conservative filler', () async {
      addProject('alpha', status: 'Roadmap: launch v2 onboarding flow.');
      usage.shown = greenWeeklyUsage(now);
      insertFinishedWorker(now.subtract(const Duration(hours: 2)));
      store.addMessage('user', 'hola', ts: now.subtract(const Duration(hours: 2)).millisecondsSinceEpoch);
      store.addProactiveProposal(
        title: 'Dismissed filler',
        project: 'alpha',
        why: 'Old',
        prompt: 'Old prompt',
        createdAt: now.subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
      );
      final oldId = store.listPendingProactiveProposals().single.id;
      store.dismissProactiveProposal(oldId);

      // Run global automatic generation.
      final globalRes = await proactive.checkAndSuggest();
      expect(globalRes.didSend, isTrue);

      // Run focused single-project manual generation.
      final focusedRes = await proactive.triggerNow(project: 'alpha');
      expect(focusedRes.didSend, isTrue);

      expect(generateCalls, hasLength(2));
      final (globalSys, globalUser) = generateCalls[0];
      final (focusedSys, focusedUser) = generateCalls[1];

      expect(focusedSys, contains('ONLY the project "alpha"'));
      expect(globalUser, contains('launched, pending, or recently dismissed'));
      expect(focusedUser, contains('launched, pending, or recently dismissed'));

      for (final sys in [globalSys, focusedSys]) {
        expect(sys, contains('STATUS.md'));
        expect(sys, contains('README.md'));
        expect(sys, contains('PARITY_MATRIX.md'));
        expect(sys, contains('ROADMAP.md'));
        expect(sys, contains('user-facing features'));
        expect(sys, contains('gameplay/UX'));
        expect(sys, contains('monetization'));
        expect(sys, contains('deploying'));
        expect(sys, contains('audit recent changes'));
        expect(sys, contains('update STATUS.md/README.md'));
        expect(sys, contains('add more unit/regression tests'));
        expect(sys, contains('read-only review'));
        expect(sys, contains('at least 2'));
        expect(sys, contains('end-to-end'));
        expect(sys, contains('recently dismissed'));
        expect(sys, isNot(contains('tests/fixes/audits')));
        expect(sys, isNot(contains('draft/audit')));
      }
    });

    test('extractDocExcerpt preserves short docs, prioritizes roadmap/next-steps over history, and shares tier budget',
        () {
      const shortDoc = '# Alpha\n\n## Novedades\nPequeño resumen.';
      expect(TelegramProactive.extractDocExcerpt(shortDoc, 500), shortDoc);

      final longNoise = List.filled(180, 'Registro histórico detallado de cambios ya publicados y cerrados.').join(' ');
      final doc = '''
# Alpha Status

Resumen ejecutivo del producto y su arquitectura vigente.

## Novedades v1.2
$longNoise

## Hecho reciente
$longNoise

## Pendientes retirados / obsoletos
- Elemento viejo descartado-marker.

## Próximos pasos
- Implementar onboarding interactivo para nuevos jugadores.
- Lanzar tienda de cosméticos v2.

## Roadmap
- Modo cooperativo de 4 jugadores.
- Publicar versión 2.0 en tiendas móviles.
''';
      final excerpt = TelegramProactive.extractDocExcerpt(doc, 1600);
      expect(excerpt.length, lessThanOrEqualTo(1600));
      expect(excerpt, contains('Resumen ejecutivo del producto'));
      expect(excerpt, contains('Próximos pasos'));
      expect(excerpt, contains('onboarding interactivo'));
      expect(excerpt, contains('Roadmap'));
      expect(excerpt, contains('Modo cooperativo de 4 jugadores'));
      expect(excerpt, isNot(contains('descartado-marker')));
      expect(excerpt, isNot(contains('## Novedades v1.2')));
      expect(excerpt, isNot(contains('## Hecho reciente')));

      // Two large score-3 sections share remaining budget so the second one is not starved.
      final bigNext = List.filled(120, 'Siguiente hito concreto de producto A.').join(' ');
      final bigRoadmap = List.filled(120, 'Entrega clave del roadmap B.').join(' ');
      final competing = '# Demo\n\n## Próximos pasos\n$bigNext\n\n## Roadmap\n$bigRoadmap';
      final fairExcerpt = TelegramProactive.extractDocExcerpt(competing, 1200);
      expect(fairExcerpt.length, lessThanOrEqualTo(1200));
      expect(fairExcerpt, contains('## Próximos pasos'));
      expect(fairExcerpt, contains('## Roadmap'));
      expect(fairExcerpt, contains('Siguiente hito concreto de producto A.'));
      expect(fairExcerpt, contains('Entrega clave del roadmap B.'));

      // Tiny budgets must not throw and must obey <= maxChars strictly.
      for (final cap in [100, 200]) {
        final tiny = TelegramProactive.extractDocExcerpt(doc, cap);
        expect(tiny.length, lessThanOrEqualTo(cap));
        expect(tiny, isNotEmpty);
      }
    });

    test('buildContext loads top supplementary planning docs and skips audits/history', () {
      addProject('alpha', readme: '# Alpha\nCore app.', status: '## Roadmap\nShip v2.');
      final alphaDir = Directory('${projects.dir}/alpha');
      File('${alphaDir.path}/ROADMAP.md').writeAsStringSync('# Roadmap\n## Next milestone\nAlpha roadmap goal.');
      File('${alphaDir.path}/PARITY_MATRIX.md').writeAsStringSync('# Parity\n## Gaps\nAlpha parity gap.');
      File('${alphaDir.path}/MOBILE_GAPS.md').writeAsStringSync('# Mobile\nAlpha mobile gap excluded-in-alpha.');
      File('${alphaDir.path}/PLAN.md').writeAsStringSync('# Plan\nAlpha plan excluded-in-alpha.');
      File('${alphaDir.path}/audit-2026-12-20.md').writeAsStringSync('# Audit\nShould never be included audit-secret.');
      File('${alphaDir.path}/historico-openbot.md').writeAsStringSync('# History\nShould never be included hist-secret.');

      addProject('beta', readme: '# Beta\nGame project.');
      final betaDir = Directory('${projects.dir}/beta');
      File('${betaDir.path}/MOBILE_GAPS.md').writeAsStringSync('# Mobile\n## Open\nBeta mobile gap included.');
      File('${betaDir.path}/audit-old.md').writeAsStringSync('# Audit\nBeta audit excluded.');

      final focusedAlpha = proactive.buildContext(project: 'alpha')!;
      expect(focusedAlpha, contains('ROADMAP.md:'));
      expect(focusedAlpha, contains('Alpha roadmap goal.'));
      expect(focusedAlpha, contains('PARITY_MATRIX.md:'));
      expect(focusedAlpha, contains('Alpha parity gap.'));
      expect(focusedAlpha, isNot(contains('excluded-in-alpha')));
      expect(focusedAlpha, isNot(contains('audit-secret')));
      expect(focusedAlpha, isNot(contains('hist-secret')));

      final focusedBeta = proactive.buildContext(project: 'beta')!;
      expect(focusedBeta, contains('MOBILE_GAPS.md:'));
      expect(focusedBeta, contains('Beta mobile gap included.'));
      expect(focusedBeta, isNot(contains('Beta audit excluded.')));

      final global = proactive.buildContext()!;
      expect(global, contains('ROADMAP.md:'));
      expect(global, contains('Alpha roadmap goal.'));
      expect(global, isNot(contains('Alpha parity gap.')), reason: 'global mode caps extra docs at 1 per project');
      expect(global, contains('MOBILE_GAPS.md:'));
      expect(global, contains('Beta mobile gap included.'));
      expect(global, isNot(contains('audit-secret')));
      expect(global, isNot(contains('hist-secret')));
      expect(global, isNot(contains('Beta audit excluded.')));
    });
  });
}
