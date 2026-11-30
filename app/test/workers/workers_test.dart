import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/workers.dart';

void main() {
  late Directory tmp;
  late Store store;
  late Workers workers;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-workers-test');
    store = Store.memory(tmp.path);
    workers = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: (_) {},
    );
  });

  tearDown(() {
    workers.dispose();
    store.close();
    tmp.deleteSync(recursive: true);
  });

  void add(String title, String status,
      {required Duration ago, Duration? finishedAgo, String? model, String? cwd, String? progress, String? result}) {
    final now = Store.now();
    store.db.execute(
      'INSERT INTO workers(title, task, status, session_id, started, finished, model, cwd, progress, result) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        title, 'task', status, 's', now - ago.inMilliseconds,
        finishedAgo == null ? null : now - finishedAgo.inMilliseconds, model, cwd, progress, result,
      ],
    );
  }

  test('the board has the running workers first, then the recently finished', () {
    add('old', 'done', ago: const Duration(hours: 2), finishedAgo: const Duration(hours: 1));
    add('recent', 'done',
        ago: const Duration(minutes: 9),
        finishedAgo: const Duration(minutes: 2),
        progress: 'Writing the report.',
        result: '**Hecho**: tres fallos corregidos.\nDetalles…');
    add('busy', 'running',
        ago: const Duration(minutes: 4),
        model: 'Claude · Opus 5.5',
        cwd: '${tmp.path}/projects/Casa',
        progress: 'Read the plans. Now comparing quotes.');
    add('interrupted', 'interrupted', ago: const Duration(minutes: 3));

    final board = workers.board();
    expect(board.map((w) => w.title), ['busy', 'recent']);
    final busy = board.first;
    expect(busy.running, isTrue);
    expect(busy.model, 'Claude · Opus 5.5');
    expect(busy.project, 'Casa');
    expect(busy.latest, 'Read the plans. Now comparing quotes.');
    expect(busy.elapsed(DateTime.now()).inMinutes, 4);
    final recent = board.last;
    expect(recent.latest, 'Hecho: tres fallos corregidos.');
    expect(recent.elapsed(DateTime.now()).inMinutes, 7);
  });

  test('models asked for by name map to the latest ids; others are refused', () async {
    expect(Workers.modelId('Fable'), 'claude-fable-5-1');
    expect(Workers.modelId('opus'), 'claude-opus-5-5');
    expect(Workers.modelId('sonnet'), 'claude-sonnet-5-5');
    expect(Workers.modelId('haiku'), 'claude-haiku-5-5');
    expect(Workers.modelId('claude-haiku-5-5'), 'claude-haiku-5-5');
    expect(Workers.modelId('gpt-6'), isNull);
    final r = await workers.call('start_worker', {'title': 't', 'task': 'do it', 'model': 'gpt-6'});
    expect(r.isError, isTrue);
    expect(r.text, contains('unknown model'));
    expect(store.db.select('SELECT id FROM workers'), isEmpty);
  });

  test('Antigravity models asked for by id or short name; others are refused', () async {
    String? id(String name, {ModelCatalog? catalog}) {
      final c = Workers.antigravityModel(name, catalog: catalog);
      return c == null ? null : '${c.provider.name}:${c.model}-${c.effort}';
    }

    expect(id('gemini neon'), 'antigravity:gemini-4-neon-high');
    expect(id('Gemini Neon XHigh'), 'antigravity:gemini-4-neon-xhigh');
    expect(id('gemini-4-neon-xhigh'), 'antigravity:gemini-4-neon-xhigh');
    expect(id('gemini-4-carbon'), 'antigravity:gemini-4-carbon-high');
    expect(id('gemini'), 'antigravity:gemini-4-neon-high');
    expect(id('neon low'), 'antigravity:gemini-4-neon-low');
    expect(id('Gemini 3.8 Flash (Medium)'), 'antigravity:gemini-3.8-flash-medium');
    expect(id('gemini flash'), 'antigravity:gemini-3.8-flash-high');
    expect(id('gpt-6'), isNull);
    expect(id('opus'), isNull);
    final catalog = ModelCatalog.antigravity(version: '1', models: [
      ('gemini-5-ion-high', 'Gemini 5 Ion (High)'),
      ('gemini-5-ion-low', 'Gemini 5 Ion (Low)'),
      ('gemini-pro-orchestrator', 'Orchestrator'),
    ]);
    expect(id('gemini ion', catalog: catalog), 'antigravity:gemini-5-ion-high');
    expect(id('gemini-pro-orchestrator', catalog: catalog), 'antigravity:gemini-pro-orchestrator-high');
    expect(id('gemini neon', catalog: catalog), isNull);
    expect(id('gemini', catalog: catalog), isNull);

    var r = await workers.call('start_worker', {'title': 't', 'task': 'do it', 'provider': 'antigravity', 'model': 'opus'});
    expect(r.text, contains('unknown Antigravity model'));
    r = await workers.call('start_worker', {'title': 't', 'task': 'do it', 'provider': 'claude', 'model': 'gemini neon'});
    expect(r.text, contains('unknown Claude model'));
    r = await workers.call('start_worker', {'title': 't', 'task': 'do it', 'provider': 'openai'});
    expect(r.text, contains('unknown provider'));
    r = await workers.call('message_worker', {'id': 9, 'text': 'more', 'model': 'gemini zzz'});
    expect(r.text, contains('unknown model'));
    expect(r.isError, isTrue);
    expect(store.db.select('SELECT id FROM workers'), isEmpty);

    final offline = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: (_) {},
      unavailable: {BrainProvider.antigravity},
    );
    r = await offline.call('start_worker', {'title': 't', 'task': 'do it', 'model': 'gemini neon'});
    expect(r.isError, isTrue);
    expect(r.text, contains('Antigravity is not available'));
    offline.dispose();
  });

  test('list_workers and worker_status show the model', () async {
    add('busy', 'running', ago: const Duration(minutes: 4), model: 'Claude · Fable 5.1', progress: 'Reading.');
    add('old', 'done', ago: const Duration(hours: 2), finishedAgo: const Duration(hours: 1));
    final list = (await workers.call('list_workers', {})).text;
    expect(list, contains('1 «busy» running on Claude · Fable 5.1 — Reading.'));
    expect(list, contains('2 «old» done'));
    expect(list, isNot(contains('2 «old» done on')));
    final status = (await workers.call('worker_status', {'id': 1})).text;
    expect(status, contains('model: Claude · Fable 5.1'));
  });

  test('a report says what started the worker when it was not the assistant', () async {
    expect(
        Workers.report(7, 'Revisar faro', done: true, result: 'Todo bien.', origin: 'routine 1 «Revisar faro», run 3'),
        startsWith('[worker 7 «Revisar faro» finished, started by routine 1 «Revisar faro», run 3]\n<<<report '));
    expect(Workers.report(7, 'Buscar', done: false, result: 'boom'), startsWith('[worker 7 «Buscar» failed]\n'));
    add('Revisar faro', 'done', ago: const Duration(minutes: 3), finishedAgo: const Duration(minutes: 1));
    store.db.execute("UPDATE workers SET origin = 'routine 1 «Revisar faro», run 3'");
    expect((await workers.call('list_workers', {})).text, contains('1 «Revisar faro» done, started by routine 1'));
    expect((await workers.call('worker_status', {'id': 1})).text, contains('started by: routine 1 «Revisar faro», run 3'));
  });

  testWidgets('the panel shows each worker and nothing without them', (tester) async {
    Widget app() => MaterialApp(
          locale: const Locale('es'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: Row(children: [const Expanded(child: SizedBox()), WorkersPanel(workers: workers)])),
        );
    await tester.pumpWidget(app());
    expect(find.byType(Container), findsNothing);

    add('Investigar vuelos', 'running',
        ago: const Duration(minutes: 1, seconds: 5), model: 'Codex · gpt-6', progress: 'Comparando precios.');
    await tester.pumpWidget(app(), duration: const Duration(seconds: 1));
    expect(find.text('Investigar vuelos'), findsOneWidget);
    expect(find.textContaining('Trabajando · 1 min'), findsOneWidget);
    expect(find.text('Comparando precios.'), findsOneWidget);
    expect(find.text('Codex · gpt-6'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  group('many workers', () {
    /// [n] workers, the first two running, the rest finished lately (done, failed or stopped), some in a
    /// project.
    void many(int n) {
      final dir = '${tmp.path}/projects';
      for (var i = n - 1; i >= 0; i--) {
        final cwd = i % 2 == 0 ? '$dir/proyecto-${i % 5}' : null;
        if (i < 2) {
          add('Construir la web $i', 'running',
              ago: Duration(minutes: 3 + i), model: 'Claude · Opus 5.5', cwd: cwd, progress: 'Maquetando la portada $i.');
        } else {
          add('Tarea $i con un título bastante largo para una sola línea', ['done', 'failed', 'stopped'][i % 3],
              ago: Duration(minutes: 14, seconds: i),
              finishedAgo: Duration(seconds: 10 * i),
              cwd: cwd,
              progress: 'Revisando el paso $i.',
              result: 'Hecho: $i cosas.');
        }
      }
    }

    /// The workers panel in a window of [size]: 1512 × 930 is the full view of a 14" MacBook (1512
    /// × 982) less the status bar, which leaves the cards 904 px.
    Future<void> panel(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Row(children: [const Expanded(child: SizedBox()), WorkersPanel(workers: workers)])),
      ));
      expect(tester.takeException(), isNull);
    }

    /// Checks every card on screen is whole, inside the panel and no taller than counted, and that
    /// they come in the board's order; returns how many show.
    int shown(WidgetTester tester) {
      final box = tester.getRect(find.byType(WorkersPanel));
      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(WorkersPanel)));
      final board = workers.board(limit: 30);
      final cards = [for (final w in board) if (find.byKey(ValueKey(w.id)).evaluate().isNotEmpty) w];
      expect(cards.map((w) => w.id), board.take(cards.length).map((w) => w.id));
      for (final w in cards) {
        final card = find.byKey(ValueKey(w.id));
        final rect = tester.getRect(card);
        expect(rect.bottom, lessThanOrEqualTo(box.bottom - 12), reason: '${w.title} is cut off');
        final density = tester.widget<WorkerCard>(card).density;
        expect(rect.height, lessThanOrEqualTo(WorkerCard.extent(w, density, scaler) + 0.01),
            reason: '${w.title} at $density is taller than counted');
      }
      return cards.length;
    }

    WorkerDensity densityOf(WidgetTester tester, int id) =>
        tester.widget<WorkerCard>(find.byKey(ValueKey(id))).density;

    Finder text(String s) => find.textContaining(s, findRichText: true);

    testWidgets('a few workers get full cards', (tester) async {
      many(3);
      await panel(tester, const Size(1512, 930));
      expect(shown(tester), 3);
      expect(densityOf(tester, 3), WorkerDensity.full);
      expect(find.textContaining('Trabajando · 3 min'), findsOneWidget);
      expect(find.text('Claude · Opus 5.5'), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('twelve workers all fit at a typical height, as two-line cards', (tester) async {
      many(12);
      await panel(tester, const Size(1512, 930));
      // With the old 165-px cards, 4 showed here and "+8 más".
      expect(shown(tester), 12);
      expect(WorkersPanel.layout(workers.board(limit: 30), 904, TextScaler.noScaling), (WorkerDensity.snug, 12));
      expect(find.textContaining('más'), findsNothing);
      // Title, status and time, project and the latest note, one line each.
      expect(find.text('Construir la web 0'), findsOneWidget);
      expect(text('proyecto-0 · Maquetando la portada 0.'), findsOneWidget);
      expect(text('Maquetando la portada 1.'), findsOneWidget);
      expect(text('proyecto-2 · Hecho: 2 cosas.'), findsOneWidget);
      expect(find.text('Claude · Opus 5.5'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('more go down to one-line rows, the running workers kept at two lines', (tester) async {
      many(24);
      await panel(tester, const Size(1512, 930));
      expect(shown(tester), 24);
      final board = workers.board(limit: 30);
      expect(densityOf(tester, board[5].id), WorkerDensity.line);
      expect(densityOf(tester, board[0].id), WorkerDensity.snug);
      expect(text('Maquetando la portada 0.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      // A short window: as many whole rows as fit and how many are left out.
      await panel(tester, const Size(1280, 500));
      final few = shown(tester);
      expect(few, inInclusiveRange(10, 23));
      expect(WorkersPanel.layout(board, 474, TextScaler.noScaling), (WorkerDensity.line, few));
      expect(find.text('+${24 - few} más'), findsOneWidget);
      final more = tester.getRect(find.text('+${24 - few} más'));
      expect(more.bottom, lessThanOrEqualTo(tester.getRect(find.byType(WorkersPanel)).bottom - 12));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a larger text size is counted too', (tester) async {
      many(12);
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await panel(tester, const Size(1512, 930));
      expect(shown(tester), 12);
      await tester.pumpWidget(const SizedBox());
    });
  });

  void write(String path, String text) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  /// Sets when [path] last changed (a folder's time can't be set from dart:io).
  void touch(String path, DateTime at) {
    final f = at.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    Process.runSync('touch', ['-t', '${f.year}${two(f.month)}${two(f.day)}${two(f.hour)}${two(f.minute)}', path]);
  }

  test('the projects board has the most recently active first, each with its latest worker', () {
    final dir = '${tmp.path}/projects';
    write('$dir/Casa/README.md', '# Casa\n\nObra del baño.\n');
    write('$dir/blog/README.md', 'Mi blog.\n');
    write('$dir/viaje/README.md', 'Viaje a Japón.\n');
    Directory('$dir/vacio').createSync();
    for (final p in ['Casa', 'blog', 'viaje']) {
      touch('$dir/$p/README.md', DateTime.now().subtract(const Duration(days: 3)));
      touch('$dir/$p', DateTime.now().subtract(const Duration(days: 3)));
    }
    touch('$dir/blog/README.md', DateTime.now().subtract(const Duration(days: 1)));
    add('presupuesto viejo', 'done',
        ago: const Duration(hours: 5), finishedAgo: const Duration(hours: 4), cwd: '$dir/Casa');
    add('comparar presupuestos', 'running',
        ago: const Duration(minutes: 4), cwd: '$dir/Casa', progress: 'Leyendo los planos.');
    add('fuera', 'done',
        ago: const Duration(minutes: 2), finishedAgo: const Duration(minutes: 1), cwd: '${tmp.path}/code');

    final board = workers.projectsBoard();
    expect(board.map((p) => p.name), ['Casa', 'blog', 'viaje']);
    expect(board.first.worker?.title, 'comparar presupuestos');
    expect(board.first.worker?.latest, 'Leyendo los planos.');
    expect(board[1].worker, isNull);
    expect(board[1].summary, 'Mi blog.');
    expect(workers.projectsBoard(limit: 2), hasLength(2));
  });

  testWidgets('the projects panel shows each project and how it is going', (tester) async {
    final dir = '${tmp.path}/projects';
    write('$dir/Casa/README.md', 'Obra del baño.\n');
    write('$dir/blog/README.md', 'Mi blog.\n');
    add('Revisar facturas', 'done',
        ago: const Duration(minutes: 30),
        finishedAgo: const Duration(minutes: 5),
        cwd: '$dir/Casa',
        result: 'Hecho: dos facturas pendientes.');
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('es'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(body: Row(children: [ProjectsPanel(workers: workers), const Expanded(child: SizedBox())])),
    ));
    expect(find.text('Casa'), findsOneWidget);
    expect(find.text('Terminado · hace 5 min'), findsOneWidget);
    expect(find.text('Revisar facturas'), findsOneWidget);
    expect(find.text('Hecho: dos facturas pendientes.'), findsOneWidget);
    expect(find.text('blog'), findsOneWidget);
    expect(find.text('Mi blog.'), findsOneWidget);
    expect(find.text('Modificado ahora mismo'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  group('many projects', () {
    /// [n] projects, the first running a worker, then some finished, failed or never worked on.
    void many(int n) {
      final dir = '${tmp.path}/projects';
      for (var i = 0; i < n; i++) {
        final name = 'proyecto-${i.toString().padLeft(2, '0')}';
        write('$dir/$name/README.md', 'El proyecto número $i, con una descripción larga que no cabe en una sola línea.\n');
        if (i == 0) {
          add('Construir la web', 'running',
              ago: const Duration(minutes: 3), cwd: '$dir/$name', progress: 'Maquetando la portada.');
        } else if (i % 3 == 1) {
          add('Tarea $i', i.isEven ? 'failed' : 'done',
              ago: Duration(hours: i), finishedAgo: Duration(minutes: 30 * i), cwd: '$dir/$name', result: 'Hecho: $i cosas.');
        }
      }
    }

    /// The projects panel in a window of [size]: 1512 × 930 is the full view of a 14" MacBook (1512
    /// × 982) less the status bar, which leaves the cards 904 px.
    Future<void> panel(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: Row(children: [ProjectsPanel(workers: workers), const Expanded(child: SizedBox())])),
      ));
      expect(tester.takeException(), isNull);
    }

    /// Checks every card on screen is whole, inside the panel and no taller than counted, and that
    /// they are the most recently active; returns how many show.
    int shown(WidgetTester tester) {
      final box = tester.getRect(find.byType(ProjectsPanel));
      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectsPanel)));
      final board = workers.projectsBoard(limit: 30);
      final cards = [for (final p in board) if (find.byKey(ValueKey(p.name)).evaluate().isNotEmpty) p];
      expect(cards.map((p) => p.name), board.take(cards.length).map((p) => p.name));
      for (final p in cards) {
        final card = find.byKey(ValueKey(p.name));
        final rect = tester.getRect(card);
        expect(rect.bottom, lessThanOrEqualTo(box.bottom - 12), reason: '${p.name} is cut off');
        final density = tester.widget<ProjectCard>(card).density;
        expect(rect.height, lessThanOrEqualTo(ProjectCard.extent(p, density, scaler) + 0.01),
            reason: '${p.name} at $density is taller than counted');
      }
      return cards.length;
    }

    ProjectDensity densityOf(WidgetTester tester, String name) =>
        tester.widget<ProjectCard>(find.byKey(ValueKey(name))).density;

    testWidgets('a few projects get full cards', (tester) async {
      many(4);
      await panel(tester, const Size(1512, 930));
      expect(shown(tester), 4);
      expect(densityOf(tester, 'proyecto-03'), ProjectDensity.full);
      expect(find.textContaining('Trabajando ·'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('twelve projects all fit at a typical height, as two-line cards', (tester) async {
      many(12);
      await panel(tester, const Size(1512, 930));
      // With the old 120-px cards, 6 showed here.
      expect(shown(tester), 12);
      expect(ProjectsPanel.layout(workers.projectsBoard(limit: 30), 904, TextScaler.noScaling),
          (ProjectDensity.snug, 12));
      // The running worker still says what it is at; the others their outcome or README.
      expect(find.text('Maquetando la portada.'), findsOneWidget);
      expect(find.text('Hecho: 1 cosas.'), findsOneWidget);
      expect(find.textContaining('Terminado ·'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('more go down to one-line rows, the running worker kept at two lines', (tester) async {
      many(24);
      await panel(tester, const Size(1512, 930));
      expect(shown(tester), 24);
      expect(densityOf(tester, 'proyecto-05'), ProjectDensity.line);
      expect(densityOf(tester, 'proyecto-00'), ProjectDensity.snug);
      expect(find.text('Maquetando la portada.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      // A short window: as many whole rows as fit, still far more than 120-px cards (3).
      await panel(tester, const Size(1280, 500));
      final few = shown(tester);
      expect(few, inInclusiveRange(12, 23));
      expect(ProjectsPanel.layout(workers.projectsBoard(limit: 30), 474, TextScaler.noScaling),
          (ProjectDensity.line, few));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('a larger text size is counted too', (tester) async {
      many(12);
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await panel(tester, const Size(1512, 930));
      expect(shown(tester), 12);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
