import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/project_status_text.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/settings.dart';
import 'package:minerva/display/display_runner.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/phone_host.dart';
import 'package:minerva/remote/remote_assistant.dart';
import 'package:minerva/remote/remote_projects.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/todos/todos.dart';
import 'package:minerva/workers/workers.dart';
import 'package:sqlite3/sqlite3.dart';

final _t0 = DateTime(2026, 12, 15, 12, 0);

Widget _harness(
  Widget child, {
  Size size = const Size(420, 600),
  bool looseHeight = false,
  Locale locale = const Locale('es'),
}) =>
    MaterialApp(
      theme: minervaTheme(),
      locale: locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: looseHeight
            ? Align(alignment: Alignment.topCenter, child: SizedBox(width: size.width, child: child))
            : Center(child: SizedBox(width: size.width, height: size.height, child: child)),
      ),
    );

TodoItem _todo(int id, String text, {String project = '', bool done = false}) => TodoItem(
      id: id,
      project: project,
      text: text,
      done: done,
      createdAt: _t0.add(Duration(minutes: id)),
      doneAt: done ? _t0.add(Duration(minutes: id + 1)) : null,
    );

void main() {
  tearDown(() {
    languageSetting.value = null;
    assistantNameSetting.value = defaultAssistantName;
  });

  group('Store todos CRUD & migration', () {
    late Directory tmp;
    late Store store;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-todos-store-test');
      store = Store.memory(tmp.path);
    });

    tearDown(() {
      store.close();
      tmp.deleteSync(recursive: true);
    });

    test('add, list, filter, done/reopen, delete and open counts', () {
      expect(store.listTodos(), isEmpty);
      expect(store.openTodoCountsByProject(), isEmpty);

      final g1 = store.addTodo('  Comprar leche  ', createdAt: 1000);
      final p1 = store.addTodo('Publicar v1.5', project: 'Minerva', createdAt: 2000);
      final p2 = store.addTodo('Revisar iconos', project: 'minerva', createdAt: 3000);
      final a1 = store.addTodo('Subir capturas', project: 'arca', createdAt: 4000);

      expect(() => store.addTodo('   '), throwsArgumentError);

      expect(store.listTodos().map((t) => t.id), [g1, p1, p2, a1]);
      expect(store.listTodos(project: '').map((t) => (t.id, t.text, t.isGeneric)), [(g1, 'Comprar leche', true)]);
      // Case-insensitive lookup via COLLATE NOCASE.
      expect(store.listTodos(project: 'MINERVA').map((t) => t.id), [p1, p2]);
      expect(store.openTodoCountsByProject(), {'': 1, 'minerva': 2, 'arca': 1});
      expect(store.openTodosByProject()['minerva']?.map((t) => t.text), ['Publicar v1.5', 'Revisar iconos']);

      // Mark done sets doneAt and excludes from open lists and counts.
      expect(store.setTodoDone(p1, done: true, doneAt: 5000), isTrue);
      final doneItem = store.todoById(p1)!;
      expect(doneItem.done, isTrue);
      expect(doneItem.doneAt, DateTime.fromMillisecondsSinceEpoch(5000));
      expect(store.listTodos(project: 'minerva').map((t) => t.id), [p2]);
      expect(store.listTodos(project: 'minerva', includeDone: true).map((t) => (t.id, t.done)), [
        (p2, false),
        (p1, true),
      ]);
      expect(store.openTodoCountsByProject(), {'': 1, 'minerva': 1, 'arca': 1});

      // Reopen clears doneAt and restores count.
      expect(store.setTodoDone(p1, done: false), isTrue);
      expect(store.todoById(p1)!.done, isFalse);
      expect(store.todoById(p1)!.doneAt, isNull);
      expect(store.openTodoCountsByProject()['minerva'], 2);

      // Delete removes item and missing ids return false.
      expect(store.deleteTodo(a1), isTrue);
      expect(store.todoById(a1), isNull);
      expect(store.deleteTodo(9999), isFalse);
      expect(store.setTodoDone(9999), isFalse);
      expect(store.openTodoCountsByProject(), {'': 1, 'minerva': 2});
    });

    test('migrates existing v12 database to v13 preserving data', () async {
      final dbDir = '${tmp.path}/v12';
      Directory(dbDir).createSync(recursive: true);
      final raw = sqlite3.open('$dbDir/minerva.db');
      raw.execute('''
        CREATE TABLE kv (key TEXT PRIMARY KEY, value TEXT NOT NULL);
        CREATE TABLE project_status (
          project TEXT PRIMARY KEY COLLATE NOCASE,
          status TEXT NOT NULL,
          updated INTEGER NOT NULL,
          icon TEXT,
          stats TEXT
        );
        INSERT INTO project_status(project, status, updated, icon, stats)
          VALUES ('minerva', 'Ready', 1234, 'ai', ':live: 1.4.1');
        PRAGMA user_version = 12;
      ''');
      raw.close();

      final upgraded = await Store.open(dbDir);
      addTearDown(upgraded.close);

      expect(upgraded.db.select('PRAGMA user_version').first.values.first, 13);
      expect(upgraded.projectStatus('minerva'), 'Ready');
      expect(upgraded.projectStatsFor('minerva'), ':live: 1.4.1');
      final id = upgraded.addTodo('Probar migración', project: 'minerva');
      expect(upgraded.listTodos(project: 'minerva').single.id, id);
    });
  });

  group('Todos service & MCP tool', () {
    late Directory tmp;
    late Store store;
    late Projects projects;
    late Todos todos;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-todos-tool-test');
      store = Store.memory(tmp.path);
      Directory('${tmp.path}/projects/Minerva').createSync(recursive: true);
      File('${tmp.path}/projects/Minerva/README.md').writeAsStringSync('Voice assistant');
      Directory('${tmp.path}/projects/arca').createSync(recursive: true);
      File('${tmp.path}/projects/arca/README.md').writeAsStringSync('App');
      projects = Projects('${tmp.path}/projects');
      todos = Todos(store: store, projects: projects);
    });

    tearDown(() {
      todos.dispose();
      store.close();
      tmp.deleteSync(recursive: true);
    });

    test('add, list, done, reopen, delete and ChangeNotifier reactivity', () async {
      var notifications = 0;
      todos.addListener(() => notifications++);

      // Generic add.
      final r1 = await todos.call('todo', {'action': 'add', 'text': 'Llamar al dentista'});
      expect(r1.isError, isFalse);
      expect(r1.text, 'added todo 1: Llamar al dentista');
      expect(notifications, 1);

      // Project add canonicalizes case.
      final r2 = await todos.call('todo', {'action': 'add', 'text': 'Revisar tests', 'project': 'minerva'});
      expect(r2.isError, isFalse);
      expect(r2.text, 'added todo 2 [Minerva]: Revisar tests');
      expect(notifications, 2);

      // Unknown project errors cleanly without notifying.
      final badProj = await todos.call('todo', {'action': 'add', 'text': 'Algo', 'project': 'inexistente'});
      expect(badProj.isError, isTrue);
      expect(badProj.text, contains('no project "inexistente"'));
      expect(badProj.text, contains('Minerva'));
      expect(notifications, 2);

      // Empty text errors.
      expect((await todos.call('todo', {'action': 'add', 'text': '  '})).isError, isTrue);

      // List all, generic only, and project only.
      final listAll = await todos.call('todo', {'action': 'list'});
      expect(listAll.text, contains('[1] [ ] Llamar al dentista'));
      expect(listAll.text, contains('[2] [ ] (Minerva) Revisar tests'));

      final listGeneric = await todos.call('todo', {'action': 'list', 'project': ''});
      expect(listGeneric.text, '[1] [ ] Llamar al dentista');

      final listProject = await todos.call('todo', {'action': 'list', 'project': 'minerva'});
      expect(listProject.text, '[2] [ ] Revisar tests');

      // Mark done and list with/without include_done.
      final doneRes = await todos.call('todo', {'action': 'done', 'id': 2});
      expect(doneRes.isError, isFalse);
      expect(doneRes.text, 'marked todo 2 done');
      expect(notifications, 3);

      expect((await todos.call('todo', {'action': 'list', 'project': 'Minerva'})).text, 'no open todos for Minerva');
      final withDone = await todos.call('todo', {'action': 'list', 'project': 'Minerva', 'include_done': true});
      expect(withDone.text, '[2] [x] Revisar tests');

      // Reopen via done: false.
      final reopen = await todos.call('todo', {'action': 'done', 'id': 2, 'done': false});
      expect(reopen.isError, isFalse);
      expect(reopen.text, 'reopened todo 2');
      expect(notifications, 4);

      // Delete.
      final del = await todos.call('todo', {'action': 'delete', 'id': 1});
      expect(del.isError, isFalse);
      expect(del.text, 'deleted todo 1');
      expect(notifications, 5);

      // Missing id does not notify.
      expect((await todos.call('todo', {'action': 'delete', 'id': 99})).isError, isTrue);
      expect((await todos.call('todo', {'action': 'done', 'id': 99})).isError, isTrue);
      expect((await todos.call('todo', {'action': 'unknown'})).isError, isTrue);
      expect(notifications, 5);
    });
  });

  group('ProjectCard & GenericTodosCard widgets', () {
    testWidgets('ProjectCard shows numeric badge collapsed & expanded, expands even with short status, and checks off without collapsing',
        (tester) async {
      final toggled = <int>[];
      final items = [
        _todo(1, 'Arreglar audio', project: 'minerva'),
        _todo(2, 'Subir release', project: 'minerva'),
        _todo(3, 'Ya completado', project: 'minerva', done: true),
      ];
      final proj = ProjectInfo(
        name: 'minerva',
        summary: 'Asistente',
        status: 'Todo listo.',
        modified: _t0,
        todos: items,
      );

      await tester.pumpWidget(_harness(
        ProjectCard(
          project: proj,
          density: ProjectDensity.full,
          now: _t0,
          onToggleTodo: (t) => toggled.add(t.id),
        ),
        size: const Size(280, 400),
        looseHeight: true,
      ));

      // Badge visible when collapsed with count 2; todo rows hidden while collapsed.
      expect(find.byKey(ProjectCard.todoBadgeKey('minerva')), findsOneWidget);
      expect(find.descendant(of: find.byKey(ProjectCard.todoBadgeKey('minerva')), matching: find.text('2')), findsOneWidget);
      expect(find.byKey(ProjectCard.expandedTodosKey), findsNothing);

      // Collapsed height respects ProjectCard.extent at scale 1.0 and 1.3.
      final scaler1 = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      expect(
        tester.getSize(find.byType(ProjectCard)).height,
        lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler1) + 0.01),
      );

      // Tap card -> expands even though status is short (1 line).
      await tester.tap(find.byType(ProjectCard));
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.expandedTodosKey), findsOneWidget);
      expect(find.byKey(ProjectCard.todoBadgeKey('minerva')), findsOneWidget);
      expect(find.text('Arreglar audio'), findsOneWidget);
      expect(find.text('Subir release'), findsOneWidget);
      expect(find.text('Ya completado'), findsNothing);

      // Tapping a todo checkbox calls onToggleTodo WITHOUT collapsing the card.
      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(1)));
      await tester.pumpAndSettle();
      expect(toggled, [1]);
      expect(find.byKey(ProjectCard.expandedTodosKey), findsOneWidget);
    });

    testWidgets('ProjectCard with badge stays within ProjectCard.extent at textScaleFactor 1.3', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final proj = ProjectInfo(
        name: 'minerva-app',
        summary: 'Asistente',
        status: ':users: 120 · :live: 1.4.1',
        modified: _t0,
        todos: [_todo(1, 'Tarea 1', project: 'minerva-app'), _todo(2, 'Tarea 2', project: 'minerva-app')],
      );
      await tester.pumpWidget(_harness(
        ProjectCard(project: proj, density: ProjectDensity.full, now: _t0),
        size: const Size(260, 400),
        looseHeight: true,
      ));
      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectCard)));
      expect(
        tester.getSize(find.byType(ProjectCard)).height,
        lessThanOrEqualTo(ProjectCard.extent(proj, ProjectDensity.full, scaler) + 0.01),
      );
    });

    testWidgets('ProjectCard with active running worker also shows badge and expands todos on tap', (tester) async {
      final toggled = <int>[];
      final proj = ProjectInfo(
        name: 'arca',
        summary: 'App',
        modified: _t0,
        todos: [_todo(5, 'Validar paywall', project: 'arca')],
        worker: WorkerInfo(
          id: 9,
          title: 'Build iOS',
          status: 'running',
          started: _t0.subtract(const Duration(seconds: 30)),
          project: 'arca',
          progress: 'Compilando…',
        ),
        runningWorkers: [
          WorkerInfo(
            id: 9,
            title: 'Build iOS',
            status: 'running',
            started: _t0.subtract(const Duration(seconds: 30)),
            project: 'arca',
            progress: 'Compilando…',
          ),
        ],
      );

      await tester.pumpWidget(_harness(
        ProjectCard(
          project: proj,
          density: ProjectDensity.full,
          now: _t0,
          onToggleTodo: (t) => toggled.add(t.id),
        ),
        size: const Size(280, 400),
        looseHeight: true,
      ));

      expect(find.byKey(ProjectCard.todoBadgeKey('arca')), findsOneWidget);
      expect(find.text('Validar paywall'), findsNothing);

      await tester.tap(find.byType(ProjectCard));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('Validar paywall'), findsOneWidget);

      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(5)));
      await tester.pump();
      expect(toggled, [5]);
    });

    testWidgets('TodoCountBadge uses Minerva warning amber fill with dark text on project & generic cards',
        (tester) async {
      final idleProject = ProjectInfo(
        name: 'minerva',
        summary: 'Asistente',
        status: 'Listo.',
        modified: _t0,
        todos: [_todo(1, 'Revisar alerta', project: 'minerva')],
      );
      await tester.pumpWidget(_harness(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GenericTodosCard(
              key: GenericTodosCard.cardKey,
              todos: [_todo(2, 'Tarea general')],
              density: ProjectDensity.full,
            ),
            const SizedBox(height: 8),
            ProjectCard(project: idleProject, density: ProjectDensity.full, now: _t0),
          ],
        ),
        size: const Size(280, 400),
        looseHeight: true,
      ));

      for (final key in [GenericTodosCard.badgeKey, ProjectCard.todoBadgeKey('minerva')]) {
        final badgeFinder = find.byKey(key);
        expect(badgeFinder, findsOneWidget);
        final container = tester.widget<Container>(
          find.descendant(of: badgeFinder, matching: find.byType(Container)),
        );
        final decoration = container.decoration! as BoxDecoration;
        expect(decoration.color, ProjectStatusMarkup.amber);
        expect(decoration.color, TodoCountBadge.backgroundColor);

        final label = tester.widget<Text>(
          find.descendant(of: badgeFinder, matching: find.byType(Text)),
        );
        expect(label.style?.color, TodoCountBadge.foregroundColor);
        expect(label.style?.fontWeight, FontWeight.w700);
      }
    });
  });

  group('ProjectsPanel reactive todos (macOS)', () {
    late Directory tmp;
    late Store store;
    late Projects projects;
    late Workers workers;
    late Todos todos;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('minerva-todos-panel-test');
      store = Store.memory(tmp.path);
      for (final name in ['minerva', 'arca']) {
        Directory('${tmp.path}/projects/$name').createSync(recursive: true);
        File('${tmp.path}/projects/$name/README.md').writeAsStringSync('Resumen de $name.');
      }
      projects = Projects('${tmp.path}/projects');
      workers = Workers(store: store, hostTools: const [], projects: projects, notify: (_) {});
      todos = Todos(store: store, projects: projects);
    });

    tearDown(() {
      todos.dispose();
      workers.dispose();
      store.close();
      tmp.deleteSync(recursive: true);
    });

    testWidgets('hides generic card when empty, reacts live to agent todo tool and checkbox toggles', (tester) async {
      const size = Size(1512, 930);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(_harness(
        ProjectsPanel(workers: workers, todos: todos),
        size: size,
      ));

      // No generic todos -> GenericTodosCard hidden; no badges on projects.
      expect(find.byKey(GenericTodosCard.cardKey), findsNothing);
      expect(find.byKey(ProjectCard.todoBadgeKey('minerva')), findsNothing);

      // Agent adds a generic todo and two project todos -> UI updates reactively.
      await todos.call('todo', {'action': 'add', 'text': 'Pagar seguro'});
      await todos.call('todo', {'action': 'add', 'text': 'Revisar PR', 'project': 'minerva'});
      await todos.call('todo', {'action': 'add', 'text': 'Lanzar v1.5', 'project': 'minerva'});
      await tester.pumpAndSettle();

      expect(find.byKey(GenericTodosCard.cardKey), findsOneWidget);
      expect(find.text('Pendientes'), findsOneWidget);
      expect(find.descendant(of: find.byKey(GenericTodosCard.badgeKey), matching: find.text('1')), findsOneWidget);
      expect(find.text('Pagar seguro'), findsOneWidget);

      // Generic card sits inside left column and stays clear of the orb.
      final orb = OrbLayout.of(size);
      final genericRect = tester.getRect(find.byKey(GenericTodosCard.cardKey));
      expect(genericRect.right, lessThanOrEqualTo(orb.columnWidth + 0.01));

      // Project minerva shows badge "2".
      final badge = find.byKey(ProjectCard.todoBadgeKey('minerva'));
      expect(badge, findsOneWidget);
      expect(find.descendant(of: badge, matching: find.text('2')), findsOneWidget);

      // Check off generic todo -> GenericTodosCard disappears immediately.
      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(1)));
      await tester.pumpAndSettle();
      expect(find.byKey(GenericTodosCard.cardKey), findsNothing);
      expect(todos.openGeneric(), isEmpty);

      // Expand minerva card by hover, check off first project todo -> badge drops to 1 and card stays open.
      final minervaCard = find.byKey(const ValueKey('minerva'));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(minervaCard));
      await tester.pumpAndSettle();

      expect(find.text('Revisar PR'), findsOneWidget);
      expect(find.text('Lanzar v1.5'), findsOneWidget);

      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(2)));
      await tester.pumpAndSettle();

      expect(find.text('Revisar PR'), findsNothing);
      expect(find.text('Lanzar v1.5'), findsOneWidget);
      expect(find.descendant(of: badge, matching: find.text('1')), findsOneWidget);

      // Check off last project todo -> badge vanishes.
      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(3)));
      await tester.pumpAndSettle();
      expect(find.byKey(ProjectCard.todoBadgeKey('minerva')), findsNothing);
      expect(todos.openForProject('minerva'), isEmpty);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('GenericTodosCard caps collapsed rows at 3 with +N más and expands on tap', (tester) async {
      const size = Size(1512, 930);
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));

      for (var i = 1; i <= 5; i++) {
        todos.add('Pendiente $i');
      }
      await tester.pumpWidget(_harness(
        ProjectsPanel(workers: workers, todos: todos),
        size: size,
      ));

      expect(find.byKey(GenericTodosCard.cardKey), findsOneWidget);
      expect(find.descendant(of: find.byKey(GenericTodosCard.badgeKey), matching: find.text('5')), findsOneWidget);
      expect(find.text('Pendiente 1'), findsOneWidget);
      expect(find.text('Pendiente 3'), findsOneWidget);
      expect(find.text('Pendiente 4'), findsNothing);
      expect(find.text('+2 más'), findsOneWidget);

      final scaler = MediaQuery.textScalerOf(tester.element(find.byKey(GenericTodosCard.cardKey)));
      expect(
        tester.getSize(find.byKey(GenericTodosCard.cardKey)).height,
        lessThanOrEqualTo(GenericTodosCard.extent(5, ProjectDensity.full, scaler) + 0.01),
      );

      // Tap header to expand -> all 5 shown.
      await tester.tap(find.text('Pendientes'));
      await tester.pumpAndSettle();
      expect(find.text('Pendiente 4'), findsOneWidget);
      expect(find.text('Pendiente 5'), findsOneWidget);
      expect(find.text('+2 más'), findsNothing);

      await tester.pumpWidget(const SizedBox());
    });
  });

  group('Mobile sync & RemoteProjectsPage todos', () {
    test('project and generic todos survive SentProjects JSON round-trip and clear', () {
      final msg = jsonDecode(jsonEncode({
        't': 'projects',
        ...SentProjects.message(
          [
            ProjectInfo(
              name: 'minerva',
              summary: 'Assistant',
              status: 'Ready',
              modified: _t0,
              todos: [_todo(10, 'Enviar APK', project: 'minerva')],
            ),
          ],
          const [],
          todos: [_todo(11, 'Comprar café')],
        ),
      })) as Map<String, dynamic>;

      final sent = SentProjects()..apply(msg);
      expect(sent.projects.single.todos.map((t) => (t.id, t.text, t.project)), [(10, 'Enviar APK', 'minerva')]);
      expect(sent.genericTodos.map((t) => (t.id, t.text, t.isGeneric)), [(11, 'Comprar café', true)]);

      sent.clear();
      expect(sent.genericTodos, isEmpty);
    });

    test('PhoneHost dispatches todo_done messages to onTodoDone', () async {
      final received = <(int, bool)>[];
      final host = PhoneHost(relay: 'ws://127.0.0.1:1', key: 'k' * 32, playRate: 24000, log: DisplayLog())
        ..onTodoDone = (id, done) => received.add((id, done));
      addTearDown(host.close);

      host.handleMessage({'t': 'hello', 'w': 390, 'h': 844, 'platform': 'android'});
      host.handleMessage({'t': 'todo_done', 'id': 42, 'done': true});
      host.handleMessage({'t': 'todo_done', 'id': 7, 'done': false});

      expect(received, [(42, true), (7, false)]);
    });

    testWidgets('RemoteProjectsPage shows generic card & project badges and sends todo_done on checkbox tap',
        (tester) async {
      final sentFrames = <Map<String, Object?>>[];
      final a = RemoteAssistant(relay: 'ws://127.0.0.1:1', key: 'k' * 32)
        ..onSendForTest = sentFrames.add;
      addTearDown(a.dispose);

      a.handleMessage({'t': 'hello', 'rate': 24000});
      a.handleMessage(jsonDecode(jsonEncode({
        't': 'projects',
        ...SentProjects.message(
          [
            ProjectInfo(
              name: 'arca',
              summary: 'App móvil',
              status: 'Estable en producción',
              modified: _t0,
              todos: [
                _todo(101, 'Actualizar capturas', project: 'arca'),
                _todo(102, 'Probar notificaciones', project: 'arca'),
              ],
            ),
          ],
          const [],
          todos: [_todo(201, 'Renovar dominio')],
        ),
      })) as Map<String, dynamic>);

      await tester.pumpWidget(_harness(
        RemoteProjectsPage(assistant: a),
        size: const Size(390, 844),
      ));

      // Generic todos card shown with badge 1 and checkbox.
      expect(find.byKey(GenericTodosCard.cardKey), findsOneWidget);
      expect(find.descendant(of: find.byKey(GenericTodosCard.badgeKey), matching: find.text('1')), findsOneWidget);
      expect(find.text('Renovar dominio'), findsOneWidget);

      // Project arca shows badge 2.
      final arcaBadge = find.byKey(ProjectCard.todoBadgeKey('arca'));
      expect(arcaBadge, findsOneWidget);
      expect(find.descendant(of: arcaBadge, matching: find.text('2')), findsOneWidget);
      expect(find.text('Actualizar capturas'), findsNothing);

      // Tap generic checkbox -> hides generic card immediately and sends todo_done.
      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(201)));
      await tester.pumpAndSettle();
      expect(find.byKey(GenericTodosCard.cardKey), findsNothing);
      expect(sentFrames.last, {'t': 'todo_done', 'id': 201, 'done': true});

      // Tap arca card -> expands to reveal project todos.
      await tester.tap(find.byKey(const ValueKey('p:arca')));
      await tester.pumpAndSettle();
      expect(find.text('Actualizar capturas'), findsOneWidget);
      expect(find.text('Probar notificaciones'), findsOneWidget);

      // Tap project todo checkbox -> decrements badge to 1, keeps card open, sends todo_done.
      await tester.tap(find.byKey(TodoCheckRow.checkboxKeyFor(101)));
      await tester.pumpAndSettle();
      expect(find.text('Actualizar capturas'), findsNothing);
      expect(find.text('Probar notificaciones'), findsOneWidget);
      expect(find.descendant(of: arcaBadge, matching: find.text('1')), findsOneWidget);
      expect(sentFrames.last, {'t': 'todo_done', 'id': 101, 'done': true});
    });
  });
}
