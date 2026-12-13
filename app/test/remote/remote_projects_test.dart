import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/project_status_text.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_projects.dart';
import 'package:minerva/remote/sent_projects.dart';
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
    // Only the report's first line travels: it is what the card shows.
    expect(s.worker!.result, 'Done: shipped');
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

  test('long texts are cut before they travel', () {
    final j = SentProjects.workerToJson(WorkerInfo(
      id: 1,
      title: 't',
      status: 'running',
      started: _t0,
      progress: 'p' * 2000,
    ));
    expect((j['progress'] as String).length, lessThan(410));
    expect(j.containsKey('result'), isFalse);
    expect(j.containsKey('finished'), isFalse);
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
}
