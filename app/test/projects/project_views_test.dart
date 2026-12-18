import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/brain/system_prompt.dart';
import 'package:minerva/display/display.dart';
import 'package:minerva/display/tool_specs.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/projects/project_views.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/workers.dart';

final _t0 = DateTime(2026, 12, 18, 12, 0);

Widget _harness(Widget child, {Size size = const Size(320, 500), bool looseHeight = false}) => MaterialApp(
      locale: const Locale('es'),
      theme: minervaTheme(),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: size.width,
            height: looseHeight ? null : size.height,
            child: child,
          ),
        ),
      ),
    );

ProjectViewItem _viewItem(
  int id, {
  String project = 'alpha',
  required String title,
  String summary = '',
  Map<String, dynamic>? view,
}) =>
    ProjectViewItem(
      id: id,
      project: project,
      title: title,
      summary: summary,
      view: view ??
          {
            'title': title,
            'subtitle': 'Resumen del proyecto',
            'body': [
              {
                'type': 'stats',
                'items': [
                  {'label': 'Tests', 'value': '100%'},
                ],
              },
              {'type': 'callout', 'tone': 'info', 'text': 'Todo listo para revisar.'},
              {
                'type': 'buttons',
                'items': [
                  {
                    'label': 'Aplicar cambio',
                    'worker': {'title': 'Aplicar cambio', 'task': 'Aplica el cambio en alpha.'},
                  },
                  'Comentar',
                ],
              },
            ],
          },
      createdAt: _t0,
    );

void main() {
  group('Store & ProjectViews MCP tool', () {
    late Directory tmp;
    late Store store;
    late Projects projects;
    late ProjectViews views;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-project-views-test');
      store = Store.memory(tmp.path);
      for (final name in ['alpha', 'Beta']) {
        Directory('${tmp.path}/projects/$name').createSync(recursive: true);
        File('${tmp.path}/projects/$name/README.md').writeAsStringSync('# $name\nDemo.');
      }
      projects = Projects('${tmp.path}/projects', home: tmp.path);
      views = ProjectViews(store: store, projects: projects);
    });

    tearDown(() {
      views.dispose();
      store.close();
      tmp.deleteSync(recursive: true);
    });

    test('project_view add/list/dismiss/delete persists full show payload and normalizes project names', () async {
      var changes = 0;
      views.addListener(() => changes++);

      final addRes = await views.call('project_view', {
        'action': 'add',
        'project': 'beta',
        'title': 'Auditoría de rendimiento',
        'subtitle': 'Resultados del benchmark',
        'summary': 'Benchmark listo (3 mejoras)',
        'body': [
          {
            'type': 'stats',
            'items': [
              {'label': 'LCP', 'value': '1.8s', 'delta': '-0.7s'},
            ],
          },
          {
            'type': 'buttons',
            'items': [
              {
                'label': 'Optimizar ahora',
                'worker': {'title': 'Optimizar LCP', 'task': 'Aplica mejoras LCP en Beta.'},
              },
              {'label': 'Explicar detalle', 'message': 'Explícame el informe LCP'},
              {'label': 'Descartar', 'dismiss': true},
              'Otra opción',
            ],
          },
        ],
      });
      expect(addRes.isError, isFalse);
      expect(addRes.text, contains('[Beta]'));
      expect(changes, 1);

      final item = views.pendingForProject('BETA').single;
      expect(item.project, 'Beta');
      expect(item.title, 'Auditoría de rendimiento');
      expect(item.summary, 'Benchmark listo (3 mejoras)');
      expect(item.label, 'Benchmark listo (3 mejoras)');
      expect(item.view['subtitle'], 'Resultados del benchmark');
      expect(item.view['body'], hasLength(2));

      // Programmed button actions match DisplayController's standard `[display]` event format.
      final workerAct = ProjectViews.matchButtonAction(
        item,
        '[display] pressed button 1 "Optimizar ahora" in "Auditoría de rendimiento"',
      );
      expect(workerAct, isNotNull);
      expect(workerAct!.launchesWorker, isTrue);
      expect(workerAct.workerTitle, 'Optimizar LCP');
      expect(workerAct.workerTask, 'Aplica mejoras LCP en Beta.');

      final msgAct = ProjectViews.matchButtonAction(
        item,
        '[display] pressed button 2 "Explicar detalle" in "Auditoría de rendimiento"',
      );
      expect(msgAct, isNotNull);
      expect(msgAct!.sendsMessage, isTrue);
      expect(msgAct.message, 'Explícame el informe LCP');

      final dismissAct = ProjectViews.matchButtonAction(
        item,
        '[display] pressed button 3 "Descartar" in "Auditoría de rendimiento"',
      );
      expect(dismissAct, isNotNull);
      expect(dismissAct!.dismissOnly, isTrue);

      final plainAct = ProjectViews.matchButtonAction(
        item,
        '[display] pressed button 4 "Otra opción" in "Auditoría de rendimiento"',
      );
      expect(plainAct, isNull, reason: 'plain string buttons flow directly to the assistant');

      // Markdown content shortcut via project_view.
      final mdRes = await views.call('project_view', {
        'action': 'add',
        'project': 'alpha',
        'title': 'Notas de deploy',
        'content': '- Subir APK\n- Verificar crashlytics',
      });
      expect(mdRes.isError, isFalse);
      final mdItem = views.pendingForProject('alpha').single;
      expect(mdItem.label, 'Notas de deploy');
      expect((mdItem.view['body'] as List).single, {
        'type': 'text',
        'text': '- Subir APK\n- Verificar crashlytics',
      });

      // Unknown project rejected cleanly.
      final bad = await views.call('project_view', {
        'action': 'add',
        'project': 'nope',
        'title': 'X',
        'content': 'Y',
      });
      expect(bad.isError, isTrue);

      // List & dismiss.
      final listRes = await views.call('project_view', {'action': 'list'});
      expect(listRes.text, contains('Benchmark listo (3 mejoras)'));
      expect(listRes.text, contains('Notas de deploy'));

      final dismissRes = await views.call('project_view', {'action': 'dismiss', 'id': item.id});
      expect(dismissRes.isError, isFalse);
      expect(views.pendingForProject('Beta'), isEmpty);
      expect(views.list(project: 'Beta', includeDismissed: true), hasLength(1));

      // Delete removes row permanently.
      final delRes = await views.call('project_view', {'action': 'delete', 'id': mdItem.id});
      expect(delRes.isError, isFalse);
      expect(views.byId(mdItem.id), isNull);
    });

    test('addFromShowArgs saves a show(project:) call directly as a pending project view', () {
      final res = views.addFromShowArgs({
        'project': 'alpha',
        'title': 'Comparativa de modelos',
        'summary': 'Comparativa lista',
        'body': [
          {
            'type': 'table',
            'columns': ['Modelo', 'Latencia'],
            'rows': [
              ['Neon', '1.1s'],
            ],
          },
        ],
      });
      expect(res.error, isNull);
      expect(res.project, 'alpha');
      final saved = views.byId(res.id!)!;
      expect(saved.label, 'Comparativa lista');
      expect(saved.view['title'], 'Comparativa de modelos');
    });

    test('Workers.projectsBoard includes pendingViews and excludes dismissed ones', () {
      final workers = Workers(store: store, hostTools: [views], projects: projects, notify: (_) {});
      addTearDown(workers.dispose);

      final id1 = views.add(
        project: 'alpha',
        title: 'Informe 1',
        view: {'title': 'Informe 1', 'body': [{'type': 'text', 'text': 'OK'}]},
      );
      final id2 = views.add(
        project: 'alpha',
        title: 'Informe 2',
        view: {'title': 'Informe 2', 'body': [{'type': 'text', 'text': 'OK'}]},
      );
      views.dismiss(id1);

      final alpha = workers.projectsBoard().firstWhere((p) => p.name == 'alpha');
      expect(alpha.pendingViews.map((v) => v.id).toList(), [id2]);
    });

    test('SentProjects round-trips views, supports findProjectView & dismissProjectViewLocal; PhoneHost dispatches open/dismiss',
        () async {
      final v1 = _viewItem(10, project: 'alpha', title: 'Informe Q4', summary: 'Q4 listo');
      final msg = jsonDecode(jsonEncode({
        't': 'projects',
        ...SentProjects.message(
          [
            ProjectInfo(
              name: 'alpha',
              summary: 'App',
              status: 'Estable',
              modified: _t0,
              pendingViews: [v1],
            ),
          ],
          const [],
        ),
      })) as Map<String, dynamic>;

      final sent = SentProjects()..apply(msg);
      final found = sent.findProjectView(10);
      expect(found, isNotNull);
      expect(found!.label, 'Q4 listo');
      expect(found.view['title'], 'Informe Q4');
      expect(found.buttonActionFor('Aplicar cambio')?.launchesWorker, isTrue);

      sent.dismissProjectViewLocal(10);
      expect(sent.findProjectView(10), isNull);
      expect(sent.projects.single.pendingViews, isEmpty);

      final opened = <int>[];
      final dismissed = <int>[];
      final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 32, playRate: 24000, log: DisplayLog())
        ..onProjectViewOpen = opened.add
        ..onProjectViewDismiss = dismissed.add;
      addTearDown(host.close);

      host.handleMessage({'t': 'hello', 'w': 390, 'h': 844, 'platform': 'android'});
      host.handleMessage({'t': 'project_view_open', 'id': 10});
      host.handleMessage({'t': 'project_view_dismiss', 'id': 10});
      expect(opened, [10]);
      expect(dismissed, [10]);
    });

    test('system prompts and show/project_view tool descriptions require trailing buttons node', () {
      expect(systemPrompt, contains('`project_view` action `add`, or `show` with `project` set'));
      expect(systemPrompt, contains('ALWAYS end with a `buttons` node'));

      final showSpec = displayToolSpecs.firstWhere((t) => t.name == 'show');
      expect(showSpec.description, contains('MUST end with `buttons`'));

      expect(ProjectViews.projectViewTool.description, contains('ALWAYS end `add` views with a `buttons` node'));
      expect(projects.promptSection(), contains('`buttons` node'));
      expect(projects.workerSection('${tmp.path}/projects/alpha'), contains('`buttons` node'));
    });
  });

  group('ProjectCard & DisplayView widgets for pending project views', () {
    testWidgets('shows compact pending view rows at bottom of ProjectCard; open & dismiss never expand card',
        (tester) async {
      final opened = <int>[];
      final dismissed = <int>[];
      final v1 = _viewItem(1, title: 'Auditoría de costes', summary: 'Costes listos (-20%)');
      final v2 = _viewItem(2, title: 'Decisión de arquitectura');
      final proj = ProjectInfo(
        name: 'alpha',
        summary: 'App',
        stats: ':live: 1.4.2',
        status: 'Estado largo diferente de las métricas para que la tarjeta sea expandible al pulsar fuera.',
        modified: _t0,
        pendingViews: [v1, v2],
      );

      await tester.pumpWidget(_harness(
        ProjectCard(
          project: proj,
          density: ProjectDensity.full,
          now: _t0,
          onOpenView: (v) => opened.add(v.id),
          onDismissView: (v) => dismissed.add(v.id),
        ),
        size: const Size(260, 500),
        looseHeight: true,
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(ProjectCard.pendingViewsKey), findsOneWidget);
      expect(find.text('Costes listos (-20%)'), findsOneWidget);
      expect(find.text('Decisión de arquitectura'), findsOneWidget);
      expect(find.byType(TodoCountBadge), findsNothing);
      expect(find.byType(TodoCheckRow), findsNothing);

      // Collapsed height fits within ProjectCard.extent.
      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      expect(
        tester.getSize(find.byType(ProjectCard)).height,
        lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler) + 0.01),
      );

      // Tap discrete × on v1 -> dismisses WITHOUT expanding card and WITHOUT opening view.
      await tester.tap(find.byKey(ProjectCard.viewDismissKey(1)));
      await tester.pumpAndSettle();
      expect(dismissed, [1]);
      expect(opened, isEmpty);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);

      // Tap row v2 -> opens view WITHOUT expanding card.
      await tester.tap(find.text('Decisión de arquitectura'));
      await tester.pumpAndSettle();
      expect(opened, [2]);
      expect(find.byKey(ProjectCard.expandedStatusKey), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('caps collapsed pending views at 3 with +N más and shows all when card expands', (tester) async {
      final proj = ProjectInfo(
        name: 'alpha',
        summary: 'App',
        status: 'Listo.',
        modified: _t0,
        pendingViews: [
          for (var i = 1; i <= 5; i++) _viewItem(i, title: 'Informe $i'),
        ],
      );

      await tester.pumpWidget(_harness(
        ProjectCard(
          project: proj,
          density: ProjectDensity.full,
          now: _t0,
          onOpenView: (_) {},
          onDismissView: (_) {},
        ),
        size: const Size(260, 500),
        looseHeight: true,
      ));
      await tester.pumpAndSettle();

      expect(find.text('Informe 1'), findsOneWidget);
      expect(find.text('Informe 3'), findsOneWidget);
      expect(find.text('Informe 4'), findsNothing);
      expect(find.text('+2 más'), findsOneWidget);

      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      expect(
        tester.getSize(find.byType(ProjectCard)).height,
        lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler) + 0.01),
      );

      // Tap card header to expand -> all 5 rows appear.
      await tester.tap(find.text('alpha'));
      await tester.pumpAndSettle();
      expect(find.text('Informe 4'), findsOneWidget);
      expect(find.text('Informe 5'), findsOneWidget);
      expect(find.text('+2 más'), findsNothing);
    });

    testWidgets('opening a project view renders real Minerva show view and button tap emits [display] event',
        (tester) async {
      final controller = DisplayController();
      addTearDown(controller.dispose);
      final events = <String>[];
      final sub = controller.userEvents.listen(events.add);
      addTearDown(sub.cancel);

      final item = _viewItem(7, title: 'Revisión de despliegue');
      final res = controller.callTool('show', item.view);
      expect(res, startsWith('ok'));

      await tester.pumpWidget(MaterialApp(
        locale: const Locale('es'),
        theme: minervaTheme(),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 900,
            height: 700,
            child: DisplayView(controller: controller),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.text('Revisión de despliegue'), findsOneWidget);
      expect(find.text('100%'), findsOneWidget);
      expect(find.text('Todo listo para revisar.'), findsOneWidget);
      expect(find.text('Aplicar cambio'), findsOneWidget);
      expect(find.text('Comentar'), findsOneWidget);

      await tester.tap(find.text('Aplicar cambio'));
      await tester.pumpAndSettle();

      expect(events, hasLength(1));
      expect(events.single, '[display] pressed button 1 "Aplicar cambio" in "Revisión de despliegue"');
      final action = ProjectViews.matchButtonAction(item, events.single);
      expect(action?.launchesWorker, isTrue);
      expect(action?.workerTask, 'Aplica el cambio en alpha.');
      expect(tester.takeException(), isNull);
    });
  });
}
