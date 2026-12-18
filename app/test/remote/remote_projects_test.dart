import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/project_status_text.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/app/proactive_proposals_panel.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_projects.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/workers.dart';

final _t0 = DateTime(2026, 12, 3, 10);

WorkerInfo _worker(int id, String title, {String status = 'running', String? project, String? result}) => WorkerInfo(
      id: id,
      title: title,
      status: status,
      started: _t0.add(Duration(minutes: id)),
      finished: status == 'running' ? null : _t0.add(Duration(minutes: id + 5)),
      model: 'Claude · Opus 5.5',
      project: project,
      progress: 'step $id',
      result: result,
    );

/// A board as the desktop builds it ([Workers.projectsBoard], [Workers.adHocBoard]).
(List<ProjectInfo>, List<WorkerInfo>) _board() => (
      [
        ProjectInfo(
          name: 'minerva',
          summary: 'The voice assistant',
          status: 'Phone projects page',
          icon: 'ai',
          modified: _t0,
          worker: _worker(7, 'Phone projects', project: 'minerva'),
          runningWorkers: [_worker(7, 'Phone projects', project: 'minerva'), _worker(6, 'Usage rings', project: 'minerva')],
        ),
        ProjectInfo(
          name: 'sparkden',
          summary: 'Games',
          status: 'Released 2.6.0',
          stats: ':users: 120 ([green]+15 30d[/green]) · :live: 2.6.0',
          icon: 'phone',
          modified: _t0.subtract(const Duration(days: 3)),
          worker: _worker(2, 'Release', status: 'done', project: 'sparkden', result: 'Done: shipped\nlong report…'),
        ),
        ProjectInfo(name: 'oshimeku', summary: 'Cards', modified: _t0.subtract(const Duration(days: 1))),
      ],
      [
        _worker(9, 'Check the weather'),
        _worker(4, 'Book a table', status: 'failed', result: 'Failed: no tables'),
      ],
    );

Map<String, dynamic> _message() {
  final (projects, adHoc) = _board();
  // Through JSON, as it travels.
  return jsonDecode(jsonEncode({'t': 'projects', ...SentProjects.message(projects, adHoc)})) as Map<String, dynamic>;
}

void main() {
  tearDown(() {
    languageSetting.value = null;
    assistantNameSetting.value = defaultAssistantName;
  });

  test('the projects board survives the trip to the phone', () {
    final b = SentProjects()..apply(_message());
    expect(b.known, isTrue);
    expect(b.projects.map((p) => p.name), ['minerva', 'sparkden', 'oshimeku']);
    final m = b.projects.first;
    expect(m.running, isTrue);
    expect(m.status, 'Phone projects page');
    expect(m.icon, 'ai');
    expect(m.runningWorkers.map((w) => w.id), [7, 6]);
    expect(m.worker!.id, 7);
    expect(m.worker!.latest, 'step 7');
    expect(m.worker!.started, _t0.add(const Duration(minutes: 7)));
    final s = b.projects[1];
    expect(s.running, isFalse);
    expect(s.stats, ':users: 120 ([green]+15 30d[/green]) · :live: 2.6.0');
    expect(s.icon, 'phone');
    expect(s.worker!.status, 'done');
    // Full multi-line report travels for expanded cards while latest stays the 1-line summary.
    expect(s.worker!.result, 'Done: shipped\nlong report…');
    expect(s.worker!.latest, 'Done: shipped');
    // No saved status: the summary, as on the desktop.
    expect(b.projects[2].status, 'Cards');
    expect(b.projects[2].stats, isNull);
    expect(b.projects[2].icon, isNull);
    expect(b.projects[2].worker, isNull);
    expect(b.runningCount, 3);
    expect(b.runningAdHoc.single.title, 'Check the weather');
    expect(b.finishedAdHoc.single.status, 'failed');
    // Idle projects order by latest worker time first, then status_at fallback, then alphabetically.
    expect(b.idleProjects.map((p) => p.name), ['sparkden', 'oshimeku']);
  });

  test('phone idleProjects orders by last worker time, ignoring newer status_at, with status_at and alphabetical fallbacks',
      () {
    final b = SentProjects()
      ..apply({
        't': 'projects',
        'projects': [
          {
            'name': 'tokunen',
            'status': ':users: 42',
            'status_at': _t0.millisecondsSinceEpoch,
            'modified': _t0.millisecondsSinceEpoch,
            'worker': {
              'id': 1,
              'title': 'Old task',
              'status': 'done',
              'started': _t0.subtract(const Duration(days: 6, hours: 1)).millisecondsSinceEpoch,
              'finished': _t0.subtract(const Duration(days: 6)).millisecondsSinceEpoch,
            },
          },
          {
            'name': 'arca',
            'status': ':users: 165',
            'status_at': _t0.add(const Duration(minutes: 5)).millisecondsSinceEpoch,
            'modified': _t0.millisecondsSinceEpoch,
            'worker': {
              'id': 2,
              'title': 'Recent task',
              'status': 'done',
              'started': _t0.subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
              'finished': _t0.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
            },
          },
          {
            'name': 'nuevo',
            'status': 'Solo estado',
            'status_at': _t0.subtract(const Duration(hours: 1)).millisecondsSinceEpoch,
            'modified': _t0.subtract(const Duration(days: 10)).millisecondsSinceEpoch,
          },
          {'name': 'zeta', 'modified': _t0.millisecondsSinceEpoch},
          {'name': 'Alfa', 'modified': _t0.subtract(const Duration(days: 30)).millisecondsSinceEpoch},
        ],
        'workers': <Object>[],
      });
    expect(b.idleProjects.map((p) => p.name), ['nuevo', 'arca', 'tokunen', 'Alfa', 'zeta']);
  });

  test('a board with missing or broken entries keeps what it can read', () {
    final b = SentProjects()
      ..apply({
        't': 'projects',
        'projects': [
          {'name': 'a', 'modified': 0},
          {'name': 'no time'},
          'junk',
          {
            'name': 'b',
            'modified': 0,
            'running': [
              {'id': 1, 'title': 'x', 'status': 'running', 'started': 0},
              {'id': 'bad'},
            ],
          },
        ],
      });
    expect(b.projects.map((p) => p.name), ['a', 'b']);
    expect(b.projects.last.runningWorkers.single.id, 1);
    expect(b.adHoc, isEmpty);
    b.clear();
    expect(b.known, isFalse);
  });

  test('long texts keep full content up to generous safety caps before cutting', () {
    final medium = 'p' * 800;
    final jMedium = SentProjects.workerToJson(WorkerInfo(
      id: 1,
      title: 't',
      status: 'running',
      started: _t0,
      progress: medium,
      question: '¿Confirmas desplegar ahora?',
    ));
    expect(jMedium['progress'], medium);
    expect(jMedium['question'], '¿Confirmas desplegar ahora?');
    expect(jMedium.containsKey('result'), isFalse);
    expect(jMedium.containsKey('finished'), isFalse);

    final huge = 'p' * 10000;
    final jHuge = SentProjects.workerToJson(WorkerInfo(
      id: 2,
      title: 't',
      status: 'done',
      started: _t0,
      finished: _t0.add(const Duration(minutes: 1)),
      progress: huge,
      result: huge,
    ));
    expect((jHuge['progress'] as String).length, SentProjects.maxProgressChars + 1);
    expect((jHuge['result'] as String).length, SentProjects.maxResultChars + 1);
  });

  testWidgets('the phone lists what is in progress first, clearly marked', (tester) async {
    tester.view.physicalSize = const Size(400, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)
      ..handleMessage({'t': 'hello'})
      ..handleMessage(_message());
    expect(a.projects.known, isTrue);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.takeException(), isNull);

    expect(find.text('Proyectos y workers'), findsOneWidget);
    expect(find.byKey(RemoteProjectsPage.inProgressKey), findsOneWidget);
    expect(find.text('EN CURSO'), findsOneWidget);
    expect(find.text('WORKERS RECIENTES'), findsOneWidget);
    expect(find.text('PROYECTOS'), findsOneWidget);
    // 2 running workers in 'minerva' get 2 individual cards, plus idle 'sparkden' and 'oshimeku'.
    expect(find.byType(ProjectCard), findsNWidgets(4));
    expect(find.byType(AdHocWorkerCard), findsNWidgets(2));

    double top(Finder f) => tester.getTopLeft(f).dy;
    final inProgress = top(find.text('EN CURSO'));
    final running7 = top(find.byKey(const ValueKey('p:minerva:7')));
    final running6 = top(find.byKey(const ValueKey('p:minerva:6')));
    final adHoc = top(find.byKey(const ValueKey('w:9')));
    final recent = top(find.text('WORKERS RECIENTES'));
    final finished = top(find.byKey(const ValueKey('w:4')));
    final projects = top(find.text('PROYECTOS'));
    final oshimeku = top(find.byKey(const ValueKey('p:oshimeku')));
    final sparkden = top(find.byKey(const ValueKey('p:sparkden')));
    expect(inProgress, lessThan(running7));
    expect(running7, lessThan(running6));
    expect(running6, lessThan(adHoc));
    expect(adHoc, lessThan(recent));
    expect(recent, lessThan(finished));
    expect(finished, lessThan(projects));
    expect(projects, lessThan(sparkden));
    expect(sparkden, lessThan(oshimeku));
    // Both running workers in the same project show their own title, progress, model and elapsed time.
    expect(find.text('Phone projects'), findsOneWidget);
    expect(find.text('step 7'), findsOneWidget);
    expect(find.text('Usage rings'), findsOneWidget);
    expect(find.text('step 6'), findsOneWidget);
    expect(find.textContaining('+1 más'), findsNothing);
    // Sparkden has stats -> shows stats collapsed, reveals full status on tap.
    expect(find.textContaining('120', findRichText: true), findsOneWidget);
    expect(find.text('Released 2.6.0'), findsNothing);
    // Custom icons survive the wire protocol and ProjectsPanel.expand (2 minerva cards -> 2 ai icons).
    expect(find.byIcon(Icons.auto_awesome_rounded), findsNWidgets(2));
    expect(find.byIcon(Icons.smartphone_rounded), findsOneWidget);
    expect(find.byIcon(Icons.folder_outlined), findsOneWidget);

    // A board where nothing runs has no in-progress section.
    a.handleMessage({
      't': 'projects',
      'projects': [
        {'name': 'sparkden', 'status': 'Released 2.6.0', 'modified': _t0.millisecondsSinceEpoch},
      ],
      'workers': <Object>[],
    });
    await tester.pump();
    expect(find.byKey(RemoteProjectsPage.inProgressKey), findsNothing);
    expect(find.byType(ProjectCard), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a desktop that sends no board says so', (tester) async {
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)..handleMessage({'t': 'hello'});
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pump();
    expect(find.textContaining('Actualiza Minerva'), findsOneWidget);
    expect(find.byType(ProjectCard), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone project cards permanently render 2 collapsed lines and expand on tap without breaking scroll',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const longRich =
        '🚀 :users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25 · '
        'paywall monitorizado en iOS y Android con métricas diarias de conversión y retención · '
        '[amber]:warn: revisar capturas nuevas de App Store antes del lanzamiento de la siguiente versión[/amber]';

    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)
      ..handleMessage({'t': 'hello'})
      ..handleMessage({
        't': 'projects',
        'projects': [
          {
            'name': 'arca',
            'status': longRich,
            'status_at': _t0.millisecondsSinceEpoch,
            'icon': 'phone',
            'modified': _t0.millisecondsSinceEpoch,
          },
          {
            'name': 'animux',
            'status': longRich,
            'status_at': _t0.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch,
            'icon': 'phone',
            'modified': _t0.subtract(const Duration(minutes: 30)).millisecondsSinceEpoch,
          },
          for (var i = 0; i < 8; i++)
            {
              'name': 'proj-$i',
              'status': 'Estado normal del proyecto $i',
              'status_at': _t0.subtract(Duration(hours: i + 1)).millisecondsSinceEpoch,
              'modified': _t0.subtract(Duration(hours: i + 1)).millisecondsSinceEpoch,
            },
        ],
        'workers': <Object>[],
      });

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);

    final arcaFinder = find.byKey(const ValueKey('p:arca'));
    final animuxFinder = find.byKey(const ValueKey('p:animux'));
    expect(arcaFinder, findsOneWidget);
    expect(animuxFinder, findsOneWidget);
    expect(find.byIcon(Icons.smartphone_rounded), findsNWidgets(2));
    expect(find.byIcon(Icons.people_outline), findsNWidgets(2));
    expect(find.byIcon(Icons.payments_outlined), findsNWidgets(2));
    expect(find.byIcon(Icons.check_circle_outline), findsNWidgets(2));
    expect(tester.widget<ProjectCard>(arcaFinder).effectiveStatusMaxLines, 2);
    expect(tester.widget<ProjectCard>(animuxFinder).effectiveStatusMaxLines, 2);

    final collapsedArca = tester.getSize(arcaFinder).height;
    final collapsedAnimux = tester.getSize(animuxFinder).height;

    // Tap arca -> expands smoothly.
    await tester.tap(arcaFinder);
    await tester.pumpAndSettle();
    expect(tester.getSize(arcaFinder).height, greaterThan(collapsedArca + 20));
    expect(tester.getSize(animuxFinder).height, closeTo(collapsedAnimux, 0.5));
    expect(tester.takeException(), isNull);

    // Tap animux -> arca collapses automatically (accordion) and animux expands.
    await tester.tap(animuxFinder);
    await tester.pumpAndSettle();
    expect(tester.getSize(arcaFinder).height, closeTo(collapsedArca, 0.5));
    expect(tester.getSize(animuxFinder).height, greaterThan(collapsedAnimux + 20));
    expect(tester.takeException(), isNull);

    // ListView still scrolls cleanly while expanded.
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('p:proj-7')), findsOneWidget);

    // Scroll back up and collapse animux on second tap.
    await tester.drag(find.byType(ListView), const Offset(0, 400));
    await tester.pumpAndSettle();
    await tester.tap(animuxFinder);
    await tester.pumpAndSettle();
    expect(tester.getSize(animuxFinder).height, closeTo(collapsedAnimux, 0.5));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('phone project cards with stats show stats collapsed and reveal compact stats + full status on tap',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)
      ..handleMessage({'t': 'hello'})
      ..handleMessage({
        't': 'projects',
        'projects': [
          {
            'name': 'arca',
            'status': 'Hecho: límite gratis bajado a 30 docs/mes y desplegado en vps3.',
            'stats': ':users: 45 ([green]+29 30d[/green] · +0 24h) · :sales: 0/100 · :live: 1.0.17',
            'status_at': _t0.millisecondsSinceEpoch,
            'icon': 'phone',
            'modified': _t0.millisecondsSinceEpoch,
          },
          {
            'name': 'oshimeku',
            'status': 'Hecho: Nano Banana 3 desplegado en producción en vps2.',
            'stats': ':users: 3 ([green]+2 30d[/green] · +0 24h) · :sales: 1 · :live: 0.3.8',
            'status_at': _t0.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
            'icon': 'phone',
            'modified': _t0.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
          },
        ],
        'workers': <Object>[],
      });

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pumpAndSettle();

    final arcaFinder = find.byKey(const ValueKey('p:arca'));
    final oshimekuFinder = find.byKey(const ValueKey('p:oshimeku'));
    expect(find.textContaining('30 docs/mes'), findsNothing);
    expect(find.textContaining('Nano Banana 3'), findsNothing);
    expect(find.byIcon(Icons.people_outline), findsNWidgets(2));
    for (final st in tester.widgetList<ProjectStatusText>(find.byType(ProjectStatusText))) {
      expect(st.maxLines, 2);
    }

    // Tap arca -> shows compact stats + full status.
    await tester.tap(arcaFinder);
    await tester.pumpAndSettle();
    expect(find.textContaining('30 docs/mes'), findsOneWidget);
    expect(find.textContaining('Nano Banana 3'), findsNothing);

    // Tap oshimeku -> accordion collapses arca and expands oshimeku.
    await tester.tap(oshimekuFinder);
    await tester.pumpAndSettle();
    expect(find.textContaining('30 docs/mes'), findsNothing);
    expect(find.textContaining('Nano Banana 3'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('mobile expanded running project worker and ad-hoc worker cards show full multi-line text without 3-line truncation',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    const longRunningTitle =
        'Reconstrucción completa del motor de física 3D, IA de animales y paridad total del servidor en producción';
    final longProgress = List.generate(
      8,
      (i) => 'Paso ${i + 1}: verificando sincronización de entidades, colisiones y eventos en el servidor remoto.',
    ).join('\n');
    const longAdHocTitle =
        'Auditoría exhaustiva de memoria, red y tiempos de respuesta en todos los servicios activos del entorno';
    final longAdHocProgress = List.generate(
      7,
      (i) => 'Línea de progreso ${i + 1}: revisando trazas y métricas sin recorte en el móvil.',
    ).join('\n');
    final longReport = [
      'Hecho: desplegado y verificado en producción.',
      for (var i = 1; i <= 8; i++)
        'Detalle $i: resultado completo de la verificación automática con enlaces y notas finales.',
    ].join('\n');

    final wire = jsonDecode(jsonEncode({
      't': 'projects',
      ...SentProjects.message(
        [
          ProjectInfo(
            name: 'kernite3d',
            summary: 'Motor 3D',
            status: 'En desarrollo activo',
            modified: _t0,
            worker: WorkerInfo(
              id: 750,
              title: longRunningTitle,
              status: 'running',
              started: _t0,
              model: 'Claude · Opus 5.5',
              project: 'kernite3d',
              progress: longProgress,
            ),
            runningWorkers: [
              WorkerInfo(
                id: 750,
                title: longRunningTitle,
                status: 'running',
                started: _t0,
                model: 'Claude · Opus 5.5',
                project: 'kernite3d',
                progress: longProgress,
              ),
            ],
          ),
        ],
        [
          WorkerInfo(
            id: 751,
            title: longAdHocTitle,
            status: 'running',
            started: _t0,
            model: 'Antigravity · Gemini 4',
            progress: longAdHocProgress,
          ),
          WorkerInfo(
            id: 748,
            title: 'Informe completo de migración',
            status: 'done',
            started: _t0.subtract(const Duration(minutes: 10)),
            finished: _t0.subtract(const Duration(minutes: 2)),
            model: 'Claude · Opus 5.5',
            result: longReport,
          ),
        ],
      ),
    })) as Map<String, dynamic>;

    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)
      ..handleMessage({'t': 'hello'})
      ..handleMessage(wire);

    Future<void> settleFrames() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));
      await tester.pump(const Duration(milliseconds: 260));
    }

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await settleFrames();
    expect(tester.takeException(), isNull);

    final runningProjectCard = find.byKey(const ValueKey('p:kernite3d:750'));
    final runningAdHocCard = find.byKey(const ValueKey('w:751'));
    final finishedAdHocCard = find.byKey(const ValueKey('w:748'));
    expect(runningProjectCard, findsOneWidget);
    expect(runningAdHocCard, findsOneWidget);
    expect(finishedAdHocCard, findsOneWidget);

    final collapsedRunningProjectH = tester.getSize(runningProjectCard).height;
    final collapsedRunningAdHocH = tester.getSize(runningAdHocCard).height;
    final collapsedFinishedAdHocH = tester.getSize(finishedAdHocCard).height;

    // Collapsed cards stay compact; multi-line report details stay hidden until expanded.
    expect(find.byKey(ProjectCard.activeNoteKey), findsNothing);
    expect(find.byKey(AdHocWorkerCard.expandedBodyKey), findsNothing);
    expect(find.textContaining('Detalle 8:'), findsNothing);

    // 1. Tap running project worker -> expands full title and full 8-line progress note (no maxLines).
    await tester.tap(runningProjectCard);
    await settleFrames();
    expect(tester.takeException(), isNull);
    final activeTitle = tester.widget<Text>(find.byKey(ProjectCard.activeTitleKey));
    final activeNote = tester.widget<Text>(find.byKey(ProjectCard.activeNoteKey));
    expect(activeTitle.maxLines, isNull);
    expect(activeTitle.overflow, isNull);
    expect(activeNote.maxLines, isNull);
    expect(activeNote.overflow, isNull);
    expect(activeNote.data, longProgress);
    // Must grow well beyond a 3-line truncation.
    expect(tester.getSize(runningProjectCard).height, greaterThan(collapsedRunningProjectH + 100));

    // Scroll down in ListView so the running ad-hoc worker is in view, then tap it -> accordion switches.
    await tester.drag(find.byType(ListView), const Offset(0, -350));
    await settleFrames();
    await tester.tap(runningAdHocCard);
    await settleFrames();
    expect(tester.takeException(), isNull);
    expect(find.byKey(ProjectCard.activeNoteKey), findsNothing);
    final runningAdHocBody = tester.widget<Text>(find.byKey(AdHocWorkerCard.expandedBodyKey));
    expect(runningAdHocBody.maxLines, isNull);
    expect(runningAdHocBody.overflow, isNull);
    expect(runningAdHocBody.data, longAdHocProgress);
    expect(tester.widget<Text>(find.text(longAdHocTitle)).maxLines, isNull);
    expect(tester.getSize(runningAdHocCard).height, greaterThan(collapsedRunningAdHocH + 100));

    // Scroll down to finished ad-hoc worker (past the tall expanded running ad-hoc card) and tap.
    await tester.scrollUntilVisible(finishedAdHocCard, 250, scrollable: find.byType(Scrollable).first);
    await settleFrames();
    await tester.tap(finishedAdHocCard);
    await settleFrames();
    expect(tester.takeException(), isNull);
    final finishedBody = tester.widget<Text>(find.byKey(AdHocWorkerCard.expandedBodyKey));
    expect(finishedBody.maxLines, isNull);
    expect(finishedBody.overflow, isNull);
    expect(finishedBody.data, contains('Detalle 8:'));
    expect(tester.getSize(finishedAdHocCard).height, greaterThan(collapsedFinishedAdHocH + 120));

    // Tap header area of the tall expanded card -> collapses cleanly back to compact mode.
    await tester.tapAt(tester.getTopLeft(finishedAdHocCard) + const Offset(40, 20));
    await settleFrames();
    expect(find.byKey(AdHocWorkerCard.expandedBodyKey), findsNothing);
    expect(tester.getSize(finishedAdHocCard).height, closeTo(collapsedFinishedAdHocH, 0.5));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('mobile expanded idle project card shows full >500-char multi-line status without truncation and scrolls cleanly',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final tabekalStatus = List.generate(
      10,
      (i) => 'Tabekal hito ${i + 1}: despliegue verificado en iOS, Android y servidor de producción sin errores.',
    ).join('\n');
    final minervaStatus = List.generate(
      10,
      (i) => 'Minerva hito ${i + 1}: sincronización completa y tarjetas móviles expandibles sin corte.',
    ).join('\n');
    expect(tabekalStatus.length, greaterThan(700));
    expect(minervaStatus.length, greaterThan(700));

    final wire = jsonDecode(jsonEncode({
      't': 'projects',
      ...SentProjects.message(
        [
          ProjectInfo(
            name: 'tabekal',
            summary: 'App de nutrición',
            status: tabekalStatus,
            stats: ':users: 320 ([green]+42 30d[/green]) · :live: 2.1.0',
            icon: 'phone',
            modified: _t0,
          ),
          ProjectInfo(
            name: 'minerva',
            summary: 'Asistente de voz',
            status: minervaStatus,
            icon: 'ai',
            modified: _t0.subtract(const Duration(hours: 1)),
          ),
        ],
        const [],
      ),
    })) as Map<String, dynamic>;

    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)
      ..handleMessage({'t': 'hello'})
      ..handleMessage(wire);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pumpAndSettle();

    final tabekalCard = find.byKey(const ValueKey('p:tabekal'));
    final minervaCard = find.byKey(const ValueKey('p:minerva'));
    final collapsedTabekalH = tester.getSize(tabekalCard).height;
    final collapsedMinervaH = tester.getSize(minervaCard).height;

    // Collapsed: tabekal shows stats only (status hidden), minerva keeps 2-line limit.
    expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
    expect(
      tester.widget<ProjectStatusText>(find.descendant(of: minervaCard, matching: find.byType(ProjectStatusText))).maxLines,
      2,
    );

    // Tap project with stats + very long status -> full status rendered with maxLines == null.
    await tester.tap(tabekalCard);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final expandedStatus = tester.widget<ProjectStatusText>(find.byKey(ProjectCard.expandedStatusKey));
    expect(expandedStatus.maxLines, isNull);
    expect(expandedStatus.text, tabekalStatus);
    expect(tester.getSize(tabekalCard).height, greaterThan(collapsedTabekalH + 200));

    // Scroll down past the tall expanded tabekal card to minerva and expand plain-status project (no stats).
    await tester.scrollUntilVisible(minervaCard, 250, scrollable: find.byType(Scrollable).first);
    await tester.pumpAndSettle();
    await tester.tap(minervaCard);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final minervaStatusWidget = tester.widget<ProjectStatusText>(
      find.descendant(of: minervaCard, matching: find.byType(ProjectStatusText)),
    );
    expect(minervaStatusWidget.maxLines, isNull);
    expect(minervaStatusWidget.text, minervaStatus);
    expect(tester.getSize(minervaCard).height, greaterThan(collapsedMinervaH + 200));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('RemoteProjectsPage card lightbulb sends proactive_trigger with project without expanding card',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sent = <Map<String, Object?>>[];
    final a = RemoteAssistant(relay: 'wss://example.invalid', key: 'k' * 43)
      ..onSendForTest = sent.add
      ..handleMessage({'t': 'hello'})
      ..handleMessage({
        't': 'projects',
        'projects': [
          {
            'name': 'alpha',
            'stats': ':live: 1.0',
            'status': 'Estado muy detallado de alpha que se mostraría al expandir la tarjeta.',
            'modified': _t0.millisecondsSinceEpoch,
          },
          {
            'name': 'beta',
            'status': 'Estado de beta.',
            'modified': _t0.subtract(const Duration(hours: 1)).millisecondsSinceEpoch,
          },
        ],
        'workers': <Object>[],
      });
    addTearDown(a.dispose);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pumpAndSettle();

    final alphaBtn = find.byKey(ProjectCard.proactiveButtonKey('alpha'));
    final betaBtn = find.byKey(ProjectCard.proactiveButtonKey('beta'));
    expect(alphaBtn, findsOneWidget);
    expect(betaBtn, findsOneWidget);

    // Tap alpha's lightbulb: sends proactive_trigger with project, shows spinner only on alpha, does NOT expand card.
    await tester.tap(alphaBtn);
    await tester.pump();
    expect(sent, [{'t': 'proactive_trigger', 'project': 'alpha'}]);
    expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
    expect(find.byKey(ProjectCard.proactiveSpinnerKey('alpha')), findsOneWidget);
    expect(find.byKey(ProjectCard.proactiveSpinnerKey('beta')), findsNothing);

    // Tapping beta while generating is ignored.
    await tester.tap(betaBtn);
    await tester.pump();
    expect(sent, hasLength(1));

    // Desktop clears generating state -> spinner disappears.
    a.handleMessage({'t': 'state', 'mode': 'idle', 'proactive_generating': false, 'proactive_generating_project': null});
    await tester.pump();
    expect(find.byKey(ProjectCard.proactiveSpinnerKey('alpha')), findsNothing);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('RemoteProjectsPage shows proactive proposals section, expands on tap, launches/dismisses, and AppBar lightbulb triggers',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sent = <Map<String, Object?>>[];
    final a = RemoteAssistant(relay: 'ws://127.0.0.1:1', key: 'k' * 32)..onSendForTest = sent.add;
    addTearDown(a.dispose);

    a.handleMessage({'t': 'hello', 'rate': 24000});
    a.handleMessage(jsonDecode(jsonEncode({
      't': 'projects',
      ...SentProjects.message(
        [ProjectInfo(name: 'alpha', summary: 'App', status: 'Estable', modified: _t0)],
        const [],
        proposals: [
          ProactiveProposal(
            id: 51,
            title: 'Auditar rendimiento móvil',
            project: 'alpha',
            why: 'Detectamos una regresión en arranque en frío.',
            prompt: 'Perfila el arranque en frío de alpha y propone mejoras.',
            status: 'pending',
            createdAt: _t0,
          ),
          ProactiveProposal(
            id: 52,
            title: 'Actualizar changelog',
            project: '',
            why: 'Faltan notas de la última versión.',
            prompt: 'Redacta el changelog de la semana.',
            status: 'pending',
            createdAt: _t0,
          ),
        ],
      ),
    })) as Map<String, dynamic>);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pumpAndSettle();

    expect(find.byKey(RemoteProjectsPage.proactiveSectionKey), findsOneWidget);
    expect(find.byKey(ProactiveProposalCard.cardKey(51)), findsOneWidget);
    expect(find.byKey(ProactiveProposalCard.cardKey(52)), findsOneWidget);

    // Tap proposal #51 to expand and see its full task prompt.
    expect(find.byKey(ProactiveProposalCard.promptKey(51)), findsNothing);
    await tester.tap(find.byKey(ProactiveProposalCard.whyKey(51)));
    await tester.pumpAndSettle();
    expect(find.byKey(ProactiveProposalCard.promptKey(51)), findsOneWidget);
    expect(find.textContaining('Perfila el arranque en frío'), findsOneWidget);

    // Tap Launch on #51 -> optimistically removed & sends proactive_launch.
    await tester.tap(find.byKey(ProactiveProposalCard.launchKey(51)));
    await tester.pumpAndSettle();
    expect(sent.last, {'t': 'proactive_launch', 'id': 51});
    expect(find.byKey(ProactiveProposalCard.cardKey(51)), findsNothing);

    // Tap Dismiss on #52 -> optimistically removed & sends proactive_dismiss; section disappears.
    await tester.tap(find.byKey(ProactiveProposalCard.dismissKey(52)));
    await tester.pumpAndSettle();
    expect(sent.last, {'t': 'proactive_dismiss', 'id': 52});
    expect(find.byKey(RemoteProjectsPage.proactiveSectionKey), findsNothing);

    // Tap AppBar lightbulb -> sends global proactive_trigger.
    await tester.tap(find.byKey(ProactiveTriggerButton.buttonKey));
    await tester.pump();
    expect(sent.last, {'t': 'proactive_trigger'});
    a.handleMessage({'t': 'state', 'mode': 'idle', 'proactive_generating': false});
    await tester.pump();
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('RemoteProjectsPage opens pending project view as show view and dismisses with × without expanding card',
      (tester) async {
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final sent = <Map<String, Object?>>[];
    final a = RemoteAssistant(relay: 'ws://127.0.0.1:1', key: 'k' * 32)..onSendForTest = sent.add;
    addTearDown(a.dispose);

    a.handleMessage({'t': 'hello', 'rate': 24000});
    a.handleMessage(jsonDecode(jsonEncode({
      't': 'projects',
      ...SentProjects.message(
        [
          ProjectInfo(
            name: 'alpha',
            summary: 'App',
            stats: ':live: 2.0',
            status: 'Estado distinto suficientemente largo como para expandir la tarjeta si se pulsa el cuerpo.',
            modified: _t0,
            pendingViews: [
              ProjectViewItem(
                id: 81,
                project: 'alpha',
                title: 'Informe semanal',
                summary: 'Métricas Q4 listas',
                view: {
                  'title': 'Informe semanal',
                  'body': [
                    {'type': 'callout', 'tone': 'ok', 'text': 'Todo en verde.'},
                    {'type': 'buttons', 'items': ['Desplegar', 'Esperar']},
                  ],
                },
                createdAt: _t0,
              ),
              ProjectViewItem(
                id: 82,
                project: 'alpha',
                title: 'Revisión de costes',
                view: {
                  'title': 'Revisión de costes',
                  'body': [
                    {'type': 'text', 'text': 'Ahorro del 18%.'},
                  ],
                },
                createdAt: _t0,
              ),
            ],
          ),
        ],
        const [],
      ),
    })) as Map<String, dynamic>);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RemoteProjectsPage(assistant: a),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Métricas Q4 listas'), findsOneWidget);
    expect(find.text('Revisión de costes'), findsOneWidget);

    // Tap × on #82 -> dismisses optimistically, sends project_view_dismiss, does NOT expand card or open display.
    await tester.tap(find.byKey(ProjectCard.viewDismissKey(82)));
    await tester.pumpAndSettle();
    expect(sent, [{'t': 'project_view_dismiss', 'id': 82}]);
    expect(find.text('Revisión de costes'), findsNothing);
    expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
    expect(a.display.isEmpty, isTrue);

    // Tap row #81 -> opens real show view on a.display immediately, sets activeProjectViewId, sends project_view_open.
    await tester.tap(find.text('Métricas Q4 listas'));
    await tester.pumpAndSettle();
    expect(sent.last, {'t': 'project_view_open', 'id': 81});
    expect(a.display.isEmpty, isFalse);
    expect(a.display.current?.title, 'Informe semanal');
    expect(a.activeProjectViewId, 81);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'mobile 360px RemoteProjectsPage -> MainView scrolls long project_view to bottom buttons, then live show stays non-scrollable',
      (tester) async {
    tester.view
      ..physicalSize = const Size(360, 740)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final sent = <Map<String, Object?>>[];
    final a = RemoteAssistant(relay: 'ws://127.0.0.1:1', key: 'k' * 32)..onSendForTest = sent.add;
    final displayEvents = <String>[];
    final sub = a.display.userEvents.listen(displayEvents.add);
    addTearDown(() async {
      await sub.cancel();
      a.dispose();
    });

    final longMobileView = <String, dynamic>{
      'title': 'Informe móvil completo',
      'subtitle': 'Resumen semanal',
      'body': [
        for (var i = 1; i <= 18; i++)
          {
            'type': 'callout',
            'tone': 'info',
            'title': 'Punto $i',
            'text': 'Texto de revisión para asegurar que el informe se lee completo haciendo scroll en Android.',
          },
        {
          'type': 'buttons',
          'items': ['Aprobar release'],
        },
      ],
    };

    a.handleMessage({'t': 'hello', 'rate': 24000});
    a.handleMessage(jsonDecode(jsonEncode({
      't': 'projects',
      ...SentProjects.message(
        [
          ProjectInfo(
            name: 'alpha',
            summary: 'App',
            status: 'Activa',
            modified: _t0,
            pendingViews: [
              ProjectViewItem(
                id: 91,
                project: 'alpha',
                title: 'Informe móvil completo',
                summary: 'Abrir informe largo',
                view: longMobileView,
                createdAt: _t0,
              ),
            ],
          ),
        ],
        const [],
      ),
    })) as Map<String, dynamic>);

    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      theme: minervaTheme(background: Colors.black).copyWith(platform: TargetPlatform.android),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: ListenableBuilder(
        listenable: Listenable.merge([a, a.display, a.projects]),
        builder: (context, _) => Scaffold(
          body: MainView(
            assistant: a,
            compactOrb: 96,
            orbTap: a.ready,
            background: Colors.black,
            actions: [
              IconButton(
                key: const ValueKey('open-projects'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => RemoteProjectsPage(assistant: a)),
                ),
                icon: const Icon(Icons.folder_outlined),
              ),
            ],
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    // Navigate to RemoteProjectsPage and tap the long pending view row.
    await tester.tap(find.byKey(const ValueKey('open-projects')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Abrir informe largo'));
    await tester.pumpAndSettle();

    expect(a.activeProjectViewId, 91);
    expect(find.byKey(DisplayView.scrollViewKey), findsOneWidget);
    expect(find.byKey(DisplayView.pinnedHeaderKey), findsOneWidget);
    // Mobile Android should NOT render the desktop RawScrollbar.
    expect(find.byKey(DisplayView.scrollbarKey), findsNothing);
    expect(a.display.overflow, 0);
    expect(a.display.fit, 1);

    final headerBefore = tester.getRect(find.byKey(DisplayView.pinnedHeaderKey));
    final scrollableFinder = find.descendant(
      of: find.byKey(DisplayView.scrollViewKey),
      matching: find.byType(Scrollable),
    );
    final scrollState = tester.state<ScrollableState>(scrollableFinder);
    expect(scrollState.position.maxScrollExtent, greaterThan(400));

    // Scroll to the bottom action button and tap it.
    await tester.scrollUntilVisible(
      find.text('Aprobar release'),
      250,
      scrollable: scrollableFinder,
    );
    await tester.pumpAndSettle();
    expect(scrollState.position.pixels, greaterThan(0));
    expect(tester.getRect(find.byKey(DisplayView.pinnedHeaderKey)).top, closeTo(headerBefore.top, 0.5));
    expect(find.byKey(StatusBar.homeKey), findsOneWidget);
    expect(find.byKey(StatusBar.dismissProjectViewKey), findsOneWidget);

    await tester.tap(find.text('Aprobar release'));
    await tester.pumpAndSettle();
    expect(
      displayEvents,
      ['[display] pressed button 1 "Aprobar release" in "Informe móvil completo"'],
    );

    // Now the desktop sends a normal live show view (active_project_view: null): must stay non-scrollable.
    a.handleMessage({'t': 'state', 'mode': 'idle', 'active_project_view': null});
    a.handleMessage({'t': 'tool', 'name': 'show', 'args': longMobileView});
    await tester.pumpAndSettle();

    expect(a.activeProjectViewId, isNull);
    expect(find.byKey(DisplayView.scrollViewKey), findsNothing);
    final sv = tester.widget<SingleChildScrollView>(
      find.descendant(of: find.byType(DisplayView), matching: find.byType(SingleChildScrollView)),
    );
    expect(sv.physics, isA<NeverScrollableScrollPhysics>());
    expect(a.display.fit, lessThan(1.0));
    expect(a.display.overflow, greaterThan(0));
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });
}
