import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/main_view.dart';
import 'package:minerva/app/projects_panel.dart';
import 'package:minerva/app/workers_panel.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/l10n/l10n.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/remote/sent_projects.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/workers.dart';

class _FakeSession implements BrainSession {
  final sent = <String>[];
  final _events = StreamController<BrainEvent>.broadcast();

  void finish(String report, {String? error}) {
    _events.add(MessageTaken());
    _events.add(TurnDone(interrupted: false, result: report, error: error));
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
      {required Duration ago,
      Duration? finishedAgo,
      String? model,
      String? cwd,
      String? progress,
      String? result,
      String? kind}) {
    final now = Store.now();
    store.db.execute(
      'INSERT INTO workers(title, task, status, session_id, started, finished, model, cwd, progress, result, kind) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        title,
        'task',
        status,
        's',
        now - ago.inMilliseconds,
        finishedAgo == null ? null : now - finishedAgo.inMilliseconds,
        model,
        cwd,
        progress,
        result,
        kind,
      ],
    );
  }

  void write(String path, String text) => File(path)
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  /// Sets when [path] last changed (a folder's time can't be set from dart:io).
  void touch(String path, DateTime at) {
    if (Platform.isWindows) {
      if (FileSystemEntity.isFileSync(path)) {
        File(path).setLastModifiedSync(at);
        return;
      }
      final escaped = path.replaceAll("'", "''");
      Process.runSync(
        'powershell.exe',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          "(Get-Item -LiteralPath '$escaped').LastWriteTime = [DateTime]::Parse('${at.toIso8601String()}')",
        ],
      );
      return;
    }
    final f = at.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    Process.runSync('touch', ['-t', '${f.year}${two(f.month)}${two(f.day)}${two(f.hour)}${two(f.minute)}', path]);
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

  test('summarizeStatus distills worker output to one clean line', () {
    expect(
      Workers.summarizeStatus(result: '## Informe final\n**Hecho.**\nSe corrigió [el fallo](https://x) en `main.dart`.\nMás texto.'),
      'Hecho: Se corrigió el fallo en main.dart.',
    );
    expect(
      Workers.summarizeStatus(result: '- **Resultado**: todo verde y listo.'),
      'Resultado: todo verde y listo.',
    );
    expect(
      Workers.summarizeStatus(result: null, progress: 'Comparando presupuestos.', title: 'Presupuestos'),
      'Comparando presupuestos.',
    );
    expect(
      Workers.summarizeStatus(result: '', progress: null, title: 'Revisar factura'),
      'Revisar factura',
    );
    final long = 'Primera frase completa con suficientes caracteres para cerrar bien aquí. Segunda frase mucho más larga que sigue y sigue sin parar.';
    expect(Workers.summarizeStatus(result: long, maxChars: 90),
        'Primera frase completa con suficientes caracteres para cerrar bien aquí.');
  });

  test('project workers auto-update project_status on done/failed, and stop_worker preserves it', () async {
    write('${tmp.path}/projects/Casa/README.md', 'Reforma de la casa.\n');
    final sessions = <_FakeSession>[];
    final w = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: (_) {},
    )..newSession = ({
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
        final s = _FakeSession();
        sessions.add(s);
        return s;
      };
    addTearDown(w.dispose);

    store.setProjectStats('Casa', ':users: 45 ([green]+29 30d[/green]) · :sales: 1');
    store.setProjectIcon('Casa', 'home');

    await w.call('start_worker', {'title': 'Presupuestos', 'task': 'Compara', 'project': 'casa'});
    sessions.last.finish('Hecho.\nPresupuesto de cocina cerrado en 9.400 euros.\nDetalles...');
    await pumpEventQueue();
    expect(store.projectStatus('Casa'), 'Hecho: Presupuesto de cocina cerrado en 9.400 euros.');
    expect(store.projectStatsFor('Casa'), ':users: 45 ([green]+29 30d[/green]) · :sales: 1');
    expect(store.projectIcon('Casa'), 'home');

    // Stopped worker does not overwrite saved status or stats.
    await w.call('start_worker', {'title': 'Otro', 'task': 'Algo', 'project': 'Casa'});
    await w.call('stop_worker', {'id': 2});
    expect(store.projectStatus('Casa'), 'Hecho: Presupuesto de cocina cerrado en 9.400 euros.');
    expect(store.projectStatsFor('Casa'), ':users: 45 ([green]+29 30d[/green]) · :sales: 1');

    // Failed worker updates status while preserving stats and icon.
    await w.call('start_worker', {'title': 'Fallido', 'task': 'Rompe', 'project': 'Casa'});
    sessions.last.finish('', error: 'No se encontró el archivo de planos.');
    await pumpEventQueue();
    expect(store.projectStatus('Casa'), 'No se encontró el archivo de planos.');
    expect(store.projectStatsFor('Casa'), ':users: 45 ([green]+29 30d[/green]) · :sales: 1');
    expect(store.projectIcon('Casa'), 'home');
  });

  test('project_status tool updates, notifies and clears project status', () async {
    write('${tmp.path}/projects/Casa/README.md', 'Obra del baño.\n');
    var notifications = 0;
    workers.addListener(() => notifications++);

    final bad = await workers.call('project_status', {'project': 'Nada', 'status': 'x'});
    expect(bad.isError, isTrue);
    expect(bad.text, contains('Projects: Casa'));

    final ok = await workers.call('project_status', {'project': 'casa', 'status': '**Listo**: azulejos elegidos.'});
    expect(ok.isError, isFalse);
    expect(store.projectStatus('Casa'), 'Listo: azulejos elegidos.');
    expect(notifications, 1);

    const rich = ':users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25';
    final richRes = await workers.call('project_status', {'project': 'casa', 'status': rich});
    expect(richRes.isError, isFalse);
    expect(store.projectStatus('Casa'), rich);
    expect(notifications, 2);

    final spec = workers.tools.firstWhere((t) => t.name == 'project_status');
    expect(spec.description, contains(':users:'));
    expect(spec.description, contains('[green]'));

    final cleared = await workers.call('project_status', {'project': 'Casa', 'status': ''});
    expect(cleared.isError, isFalse);
    expect(store.projectStatus('Casa'), isNull);
    expect(notifications, 3);

    // Icon-only update (alias normalized) without setting status.
    final iconOnly = await workers.call('project_status', {'project': 'casa', 'icon': 'family'});
    expect(iconOnly.isError, isFalse);
    expect(store.projectIcon('Casa'), 'home');
    expect(store.projectStatus('Casa'), isNull);
    expect(notifications, 4);

    // Updating status alone preserves icon.
    final statusKeepIcon = await workers.call('project_status', {'project': 'Casa', 'status': 'Todo al día.'});
    expect(statusKeepIcon.isError, isFalse);
    expect(store.projectStatus('Casa'), 'Todo al día.');
    expect(store.projectIcon('Casa'), 'home');
    expect(notifications, 5);

    // Updating icon alone preserves status.
    final iconKeepStatus = await workers.call('project_status', {'project': 'Casa', 'icon': 'auto_awesome'});
    expect(iconKeepStatus.isError, isFalse);
    expect(store.projectIcon('Casa'), 'ai');
    expect(store.projectStatus('Casa'), 'Todo al día.');
    expect(notifications, 6);

    // Clearing status preserves icon.
    final clearKeepIcon = await workers.call('project_status', {'project': 'Casa', 'status': ''});
    expect(clearKeepIcon.isError, isFalse);
    expect(store.projectStatus('Casa'), isNull);
    expect(store.projectIcon('Casa'), 'ai');
    expect(notifications, 7);

    // Resetting icon to folder preserves status when present.
    await workers.call('project_status', {'project': 'Casa', 'status': 'Con estado.', 'icon': 'mobile'});
    expect(store.projectStatus('Casa'), 'Con estado.');
    expect(store.projectIcon('Casa'), 'phone');
    final resetIcon = await workers.call('project_status', {'project': 'Casa', 'icon': 'folder'});
    expect(resetIcon.isError, isFalse);
    expect(store.projectIcon('Casa'), isNull);
    expect(store.projectStatus('Casa'), 'Con estado.');

    // Unknown icon returns error without modifying existing status; missing both also errors.
    final badIcon = await workers.call('project_status', {'project': 'Casa', 'status': 'Nuevo', 'icon': 'banana'});
    expect(badIcon.isError, isTrue);
    expect(badIcon.text, contains('unknown icon'));
    expect(store.projectStatus('Casa'), 'Con estado.');

    // Stats-only update preserves status and icon; status update preserves stats.
    const statsLine = ':users: 169 ([green]+91 30d[/green] · +6 24h) · :sales: 0 · :live: 1.0.26';
    final statsOnly = await workers.call('project_status', {'project': 'Casa', 'stats': statsLine});
    expect(statsOnly.isError, isFalse);
    expect(store.projectStatsFor('Casa'), statsLine);
    expect(store.projectStatus('Casa'), 'Con estado.');
    final boardWithStats = workers.projectsBoard();
    expect(boardWithStats.single.stats, statsLine);
    expect(boardWithStats.single.status, 'Con estado.');

    final statusKeepStats = await workers.call('project_status', {'project': 'Casa', 'status': 'Nuevo resumen.'});
    expect(statusKeepStats.isError, isFalse);
    expect(store.projectStatus('Casa'), 'Nuevo resumen.');
    expect(store.projectStatsFor('Casa'), statsLine);

    final clearStats = await workers.call('project_status', {'project': 'Casa', 'stats': ''});
    expect(clearStats.isError, isFalse);
    expect(store.projectStatsFor('Casa'), isNull);
    expect(store.projectStatus('Casa'), 'Nuevo resumen.');

    final badStats = await workers.call('project_status', {'project': 'Casa', 'stats': 123});
    expect(badStats.isError, isTrue);

    final missingAll = await workers.call('project_status', {'project': 'Casa'});
    expect(missingAll.isError, isTrue);
  });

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
        ago: const Duration(hours: 5), finishedAgo: const Duration(hours: 4), cwd: '$dir/Casa', result: 'Primer corte.');
    add('comparar presupuestos', 'running',
        ago: const Duration(minutes: 4), cwd: '$dir/Casa', progress: 'Leyendo los planos.');
    add('fuera', 'done',
        ago: const Duration(minutes: 2), finishedAgo: const Duration(minutes: 1), cwd: '${tmp.path}/code');

    final board = workers.projectsBoard();
    expect(board.map((p) => p.name), ['Casa', 'blog', 'viaje']);
    expect(board.first.worker?.title, 'comparar presupuestos');
    expect(board.first.worker?.latest, 'Leyendo los planos.');
    expect(board.first.status, 'Primer corte.');
    expect(board[1].worker, isNull);
    expect(board[1].summary, 'Mi blog.');
    expect(board[1].status, 'Mi blog.');
    expect(workers.projectsBoard(limit: 2), hasLength(2));
  });

  test('projectsBoard prioritizes running projects, tracks multiple running workers, and favors saved status', () {
    final dir = '${tmp.path}/projects';
    write('$dir/Casa/README.md', 'Obra del baño.\n');
    write('$dir/blog/README.md', 'Mi blog.\n');
    touch('$dir/Casa', DateTime.now().subtract(const Duration(days: 4)));
    touch('$dir/blog', DateTime.now());

    add('Worker A', 'running', ago: const Duration(minutes: 6), model: 'Claude · Sonnet', cwd: '$dir/Casa');
    add('Worker B', 'running',
        ago: const Duration(minutes: 2), model: 'Claude · Opus', cwd: '$dir/Casa', progress: 'Revisando cocina.');
    store.setProjectIcon('Casa', 'home');
    store.setProjectStatus('blog', 'Publicado artículo sobre Dart.');
    store.setProjectIcon('blog', 'web');

    final board = workers.projectsBoard();
    expect(board.map((p) => p.name), ['Casa', 'blog']);
    expect(board.first.running, isTrue);
    expect(board.first.icon, 'home');
    expect(board.first.runningWorkers.map((w) => w.title), ['Worker B', 'Worker A']);
    expect(board.first.worker?.title, 'Worker B');
    expect(board.last.status, 'Publicado artículo sobre Dart.');
    expect(board.last.icon, 'web');

    // Expanding multi-worker project preserves its icon on every expanded card.
    final expanded = ProjectsPanel.expand(board);
    expect(expanded.where((p) => p.name == 'Casa').map((p) => p.icon), ['home', 'home']);

    // The same board on the phone (the `projects` message, through JSON).
    final sent = SentProjects()
      ..apply(jsonDecode(jsonEncode(SentProjects.message(board, workers.adHocBoard()))) as Map<String, dynamic>);
    expect(sent.projects.map((p) => p.name), ['Casa', 'blog']);
    expect(sent.runningProjects.single.icon, 'home');
    expect(sent.runningProjects.single.runningWorkers.map((w) => w.title), ['Worker B', 'Worker A']);
    expect(sent.runningProjects.single.worker?.latest, 'Revisando cocina.');
    expect(sent.idleProjects.single.status, 'Publicado artículo sobre Dart.');
    expect(sent.idleProjects.single.icon, 'web');
    expect(sent.runningCount, 2);
  });

  test('idle projects order by latest worker time (not status_updated), then status_updated fallback, then alphabetically',
      () {
    final dir = '${tmp.path}/projects';
    for (final name in ['tokunen', 'menta', 'arca', 'nuevo', 'viejo-sin-worker', 'zeta', 'Alfa', 'beta']) {
      write('$dir/$name/README.md', 'Proyecto $name.\n');
    }
    // Touch zeta most recently to verify folder mtime does not override worker/status/alphabetical order.
    touch('$dir/zeta/README.md', DateTime.now());
    touch('$dir/zeta', DateTime.now());
    touch('$dir/Alfa/README.md', DateTime.now().subtract(const Duration(days: 30)));
    touch('$dir/Alfa', DateTime.now().subtract(const Duration(days: 30)));

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    // Workers with different finish times; tokunen & arca get fresh daily-metric status updates that must NOT bump them.
    add('Trabajo menta', 'done',
        ago: const Duration(hours: 3), finishedAgo: const Duration(hours: 2), cwd: '$dir/menta');
    add('Trabajo arca', 'done',
        ago: const Duration(hours: 4), finishedAgo: const Duration(hours: 3), cwd: '$dir/arca');
    add('Trabajo tokunen', 'done',
        ago: const Duration(days: 6, hours: 1), finishedAgo: const Duration(days: 6), cwd: '$dir/tokunen');
    store.setProjectStatus('menta', 'Estable.', updated: nowMs - const Duration(hours: 2).inMilliseconds);
    store.setProjectStatus('arca', ':users: 200', updated: nowMs - const Duration(seconds: 30).inMilliseconds);
    store.setProjectStatus('tokunen', ':users: 50', updated: nowMs - const Duration(minutes: 1).inMilliseconds);

    // Projects with no worker ever -> fallback to project_status.updated.
    store.setProjectStatus('nuevo', 'Recién creado.', updated: nowMs - const Duration(hours: 1).inMilliseconds);
    store.setProjectStatus(
      'viejo-sin-worker',
      'Estado antiguo.',
      updated: nowMs - const Duration(days: 10).inMilliseconds,
    );

    const expected = ['nuevo', 'menta', 'arca', 'tokunen', 'viejo-sin-worker', 'Alfa', 'beta', 'zeta'];
    final board = workers.projectsBoard();
    expect(board.map((p) => p.name), expected);

    // Mobile SentProjects must produce the exact same idle order even if input arrives reversed.
    final payload = jsonDecode(jsonEncode(SentProjects.message(board.reversed.toList(), const []))) as Map<String, dynamic>;
    final sent = SentProjects()..apply(payload);
    expect(sent.idleProjects.map((p) => p.name), expected);
  });

  test('adHocBoard returns running and recently finished non-project workers only', () {
    final dir = '${tmp.path}/projects';
    write('$dir/Casa/README.md', 'Obra.\n');

    add('Proyecto corriendo', 'running', ago: const Duration(minutes: 1), cwd: '$dir/Casa');
    add('Proyecto subcarpeta', 'running', ago: const Duration(minutes: 1), cwd: '$dir/Casa/sub');
    add('Ad-hoc antiguo', 'done', ago: const Duration(minutes: 10), finishedAgo: const Duration(minutes: 4));
    add('Ad-hoc reciente', 'done',
        ago: const Duration(minutes: 5), finishedAgo: const Duration(minutes: 1), result: 'Archivo listo.');
    add('Uso del Mac', 'running',
        ago: const Duration(seconds: 30), model: 'Antigravity · Hydrogen', kind: 'computer', progress: 'Abriendo Chrome.');
    add('En code', 'running', ago: const Duration(minutes: 2), cwd: '${tmp.path}/code');

    final adHoc = workers.adHocBoard();
    expect(adHoc.map((w) => w.title), ['En code', 'Uso del Mac', 'Ad-hoc reciente']);
    expect(adHoc[1].computer, isTrue);
    expect(adHoc[2].latest, 'Archivo listo.');
  });

  group('ProjectsPanel board around the orb', () {
    Future<void> panel(WidgetTester tester, Size size) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        locale: const Locale('es'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ProjectsPanel(workers: workers)),
      ));
      expect(tester.takeException(), isNull);
    }

    void manyProjects(int n, {int runningCount = 0, int runningWorkersOnFirst = 1}) {
      final dir = '${tmp.path}/projects';
      for (var i = 0; i < n; i++) {
        final name = 'proyecto-${i.toString().padLeft(2, '0')}';
        write('$dir/$name/README.md', 'Proyecto número $i con una descripción larga.\n');
        if (i < runningCount) {
          final count = i == 0 ? runningWorkersOnFirst : 1;
          for (var r = 0; r < count; r++) {
            add('Construir la web $i-$r', 'running',
                ago: Duration(minutes: 3 + r),
                model: 'Claude · Opus 5.5',
                cwd: '$dir/$name',
                progress: 'Maquetando la portada $i-$r.');
          }
        } else if (i % 3 == 1) {
          add('Tarea $i', i.isEven ? 'failed' : 'done',
              ago: Duration(hours: i),
              finishedAgo: Duration(minutes: 30 * i),
              cwd: '$dir/$name',
              result: 'Hecho: $i cosas terminadas correctamente.');
        }
      }
    }

    List<ProjectInfo> verifyProjectCards(WidgetTester tester, Size size) {
      final box = tester.getRect(find.byType(ProjectsPanel));
      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(ProjectsPanel)));
      final board = ProjectsPanel.expand(workers.projectsBoard(limit: 60));
      final orb = OrbLayout.of(size);
      final visible = <ProjectInfo>[];
      final orbCenter = Offset(size.width / 2, size.height / 2);
      final orbRadius = orb.orbSize / 2;

      for (final p in board) {
        final key = ProjectCard.keyFor(p);
        final finder = find.byKey(key);
        if (finder.evaluate().isEmpty) continue;
        visible.add(p);
        final rect = tester.getRect(finder);
        expect(rect.bottom, lessThanOrEqualTo(box.bottom - 12), reason: '${key.value} cut off vertically');
        expect(rect.left, greaterThanOrEqualTo(0), reason: '${key.value} left overflow');
        expect(rect.right, lessThanOrEqualTo(size.width), reason: '${key.value} right overflow');
        // Never intrudes into the visible orb circle (with slight tolerance for corners only outside side columns).
        final inLeft = rect.right <= orb.columnWidth + 0.01;
        final inRight = rect.left >= size.width - orb.columnWidth - 0.01;
        expect(inLeft || inRight, isTrue, reason: '${key.value} outside side columns');
        expect(
          rect.right <= orbCenter.dx - orbRadius || rect.left >= orbCenter.dx + orbRadius,
          isTrue,
          reason: '${key.value} overlaps orb horizontally',
        );
        final card = tester.widget<ProjectCard>(finder);
        expect(
          rect.height,
          lessThanOrEqualTo(ProjectCard.extent(p, card.density, scaler, statusMaxLines: card.statusMaxLines) + 0.01),
          reason: '${key.value} at ${card.density} (${card.effectiveStatusMaxLines}L) taller than counted',
        );
      }
      expect(visible.map(ProjectCard.keyFor), board.take(visible.length).map(ProjectCard.keyFor));
      return visible;
    }

    ProjectDensity densityOf(WidgetTester tester, ProjectInfo p) =>
        tester.widget<ProjectCard>(find.byKey(ProjectCard.keyFor(p))).density;

    Finder text(String s) => find.textContaining(s, findRichText: true);

    testWidgets('renders nothing when there are no projects and no ad-hoc workers', (tester) async {
      await panel(tester, const Size(1512, 930));
      expect(find.byType(ProjectCard), findsNothing);
      expect(find.byType(AdHocWorkerCard), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('few projects stay in the left column with concise one-line status', (tester) async {
      manyProjects(4);
      store.setProjectStatus('proyecto-02', 'Esperando confirmación del cliente.');
      await panel(tester, const Size(1512, 930));

      final visible = verifyProjectCards(tester, const Size(1512, 930));
      expect(visible, hasLength(4));
      final orb = OrbLayout.of(const Size(1512, 930));
      for (final p in visible) {
        final rect = tester.getRect(find.byKey(ProjectCard.keyFor(p)));
        expect(rect.right, lessThanOrEqualTo(orb.columnWidth + 0.01));
        expect(densityOf(tester, p), ProjectDensity.full);
      }
      expect(find.text('Esperando confirmación del cliente.'), findsOneWidget);
      expect(find.text('Hecho: 1 cosas terminadas correctamente.'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('19 projects spread cleanly across both columns at full density without overlapping the orb',
        (tester) async {
      manyProjects(19);
      const size = Size(1512, 930);
      await panel(tester, size);

      final visible = verifyProjectCards(tester, size);
      expect(visible, hasLength(19));
      final orb = OrbLayout.of(size);
      var leftCount = 0;
      var rightCount = 0;
      for (final p in visible) {
        final rect = tester.getRect(find.byKey(ProjectCard.keyFor(p)));
        if (rect.right <= orb.columnWidth + 0.01) leftCount++;
        if (rect.left >= size.width - orb.columnWidth - 0.01) rightCount++;
        expect(densityOf(tester, p), ProjectDensity.full);
      }
      expect(leftCount, greaterThan(0));
      expect(rightCount, greaterThan(0));
      expect(leftCount + rightCount, 19);
      expect(find.textContaining('más'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('multiple running workers in the same project each render on their own individual card',
        (tester) async {
      manyProjects(5, runningCount: 1, runningWorkersOnFirst: 2);
      await panel(tester, const Size(1512, 930));

      final visible = verifyProjectCards(tester, const Size(1512, 930));
      // 1 project with 2 running workers (2 cards) + 4 idle projects = 6 cards.
      expect(visible, hasLength(6));
      expect(find.byType(ProjectCard), findsNWidgets(6));
      expect(find.text('proyecto-00'), findsNWidgets(2));
      expect(find.text('Construir la web 0-1'), findsOneWidget);
      expect(find.text('Maquetando la portada 0-1.'), findsOneWidget);
      expect(find.text('Construir la web 0-0'), findsOneWidget);
      expect(find.text('Maquetando la portada 0-0.'), findsOneWidget);
      expect(find.text('Claude · Opus 5.5'), findsNWidgets(2));
      expect(find.textContaining('+1 más'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('short window steps down density, keeps running project at snug, and caps with +N más',
        (tester) async {
      manyProjects(28, runningCount: 1);
      const size = Size(1280, 500);
      await panel(tester, size);

      final visible = verifyProjectCards(tester, size);
      expect(visible.length, lessThan(28));
      expect(densityOf(tester, visible.first), ProjectDensity.snug);
      expect(densityOf(tester, visible.last), ProjectDensity.line);
      expect(text('Maquetando la portada 0-0.'), findsOneWidget);
      expect(find.text('+${28 - visible.length} más'), findsOneWidget);
      final moreRect = tester.getRect(find.text('+${28 - visible.length} más'));
      expect(moreRect.bottom, lessThanOrEqualTo(size.height - 12));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('larger text scale 1.3 fits cleanly without overflowing', (tester) async {
      manyProjects(19, runningCount: 1, runningWorkersOnFirst: 2);
      add('Uso del ordenador', 'running',
          ago: const Duration(seconds: 40), model: 'Antigravity · Hydrogen', kind: 'computer', progress: 'Abriendo.');
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      const size = Size(1512, 930);
      await panel(tester, size);

      final visible = verifyProjectCards(tester, size);
      // 19 projects with 2 running workers on the first = 20 individual cards.
      expect(visible, hasLength(20));
      expect(find.byType(AdHocWorkerCard), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('ad-hoc workers appear temporarily above the orb and vanish when aged out', (tester) async {
      manyProjects(4);
      add('Navegar por web', 'running',
          ago: const Duration(seconds: 25),
          model: 'Antigravity · Hydrogen',
          kind: 'computer',
          progress: 'Buscando vuelo.');
      add('Script rápido', 'done',
          ago: const Duration(minutes: 2),
          finishedAgo: const Duration(seconds: 20),
          result: 'Hecho: datos exportados.');

      const size = Size(1512, 930);
      await panel(tester, size);

      final adHocIds = [for (final w in workers.adHocBoard()) w.id];
      expect(adHocIds, hasLength(2));
      final orb = OrbLayout.of(size);
      final orbTop = (size.height - orb.orbSize) / 2;
      expect(find.byType(AdHocWorkerCard), findsNWidgets(2));
      for (final id in adHocIds) {
        final rect = tester.getRect(find.byKey(ValueKey(id)));
        expect(rect.bottom, lessThanOrEqualTo(orbTop));
        expect(rect.left, greaterThanOrEqualTo(orb.columnWidth));
        expect(rect.right, lessThanOrEqualTo(size.width - orb.columnWidth));
      }
      expect(find.text('Navegar por web'), findsOneWidget);
      expect(find.text('Buscando vuelo.'), findsOneWidget);
      expect(find.text('Script rápido'), findsOneWidget);
      expect(find.text('Hecho: datos exportados.'), findsOneWidget);

      // Age both out past the 3-minute ad-hoc window and let the panel tick + fade out.
      final stale = Store.now() - const Duration(minutes: 5).inMilliseconds;
      store.db.execute(
          "UPDATE workers SET status = 'done', finished = ? WHERE id IN (${adHocIds.join(',')})", [stale]);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(AdHocWorkerCard), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('default desktop panel size (1100x900) fits 21 projects and ad-hoc strip with +N more', (tester) async {
      manyProjects(21, runningCount: 1);
      for (var i = 0; i < 4; i++) {
        add('Ad-hoc $i', 'running',
            ago: Duration(seconds: 10 + i),
            model: 'Claude · Sonnet',
            progress: 'Paso $i en marcha.');
      }
      const size = Size(1100, 900);
      await panel(tester, size);

      final visible = verifyProjectCards(tester, size);
      expect(visible, hasLength(21));

      final scaler = MediaQuery.textScalerOf(tester.element(find.byType(AdHocWorkersStrip)));
      final adHocCards = find.byType(AdHocWorkerCard);
      expect(adHocCards, findsNWidgets(2));
      expect(find.text('+2 más'), findsOneWidget);
      for (final w in workers.adHocBoard().take(2)) {
        final f = find.byKey(ValueKey(w.id));
        final rect = tester.getRect(f);
        final card = tester.widget<AdHocWorkerCard>(f);
        expect(rect.height, lessThanOrEqualTo(AdHocWorkerCard.extent(w, card.density, scaler) + 0.01));
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('ad-hoc strip works with zero projects and in narrow windows', (tester) async {
      add('Tarea suelta', 'running', ago: const Duration(seconds: 10), progress: 'Trabajando.');
      const wide = Size(1512, 930);
      await panel(tester, wide);
      expect(find.byType(ProjectCard), findsNothing);
      expect(find.byType(AdHocWorkerCard), findsOneWidget);
      expect(tester.getRect(find.byType(AdHocWorkerCard)).bottom, lessThanOrEqualTo(OrbLayout.of(wide).topRoom));
      await tester.pumpWidget(const SizedBox());

      manyProjects(3);
      const narrow = Size(480, 700);
      await panel(tester, narrow);
      // Side columns hidden on narrow width, top strip still shown above the orb.
      expect(find.byType(ProjectCard), findsNothing);
      expect(find.byType(AdHocWorkerCard), findsOneWidget);
      expect(tester.getRect(find.byType(AdHocWorkerCard)).bottom, lessThanOrEqualTo(OrbLayout.of(narrow).topRoom));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('collapsed cards permanently keep 2 lines across 4, 19 and 24 projects and expand on hover',
        (tester) async {
      manyProjects(4);
      const longRich =
          ':users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25 · '
          'conversión de paywall estable en iOS y Android con seguimiento diario de retención y reseñas en tiendas · '
          '[amber]:warn: revisar capturas localizadas antes del próximo lanzamiento[/amber]';
      store.setProjectStatus('proyecto-00', longRich);
      await panel(tester, const Size(1512, 930));

      verifyProjectCards(tester, const Size(1512, 930));
      const cardKey = ValueKey('proyecto-00');
      final cardFinder = find.byKey(cardKey);
      final targetCard = tester.widget<ProjectCard>(cardFinder);
      expect(targetCard.density, ProjectDensity.full);
      expect(targetCard.effectiveStatusMaxLines, 2);
      final collapsedH = tester.getRect(cardFinder).height;

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(cardFinder));
      await tester.pumpAndSettle();

      expect(tester.getRect(cardFinder).height, greaterThan(collapsedH + 15));
      expect(tester.takeException(), isNull);

      await mouse.moveTo(const Offset(756, 465));
      await tester.pumpAndSettle();
      expect(tester.getRect(cardFinder).height, closeTo(collapsedH, 0.5));
      await tester.pumpWidget(const SizedBox());

      // With 19 projects at 1512x930, layout stays at full/2-lines across both columns.
      manyProjects(19);
      await panel(tester, const Size(1512, 930));
      final visible19 = verifyProjectCards(tester, const Size(1512, 930));
      expect(visible19, hasLength(19));
      final card19 = tester.widget<ProjectCard>(find.byKey(ProjectCard.keyFor(visible19.first)));
      expect(card19.density, ProjectDensity.full);
      expect(card19.effectiveStatusMaxLines, 2);
      await tester.pumpWidget(const SizedBox());

      // With 24 projects at a tight 1512x860 desktop height, density tightens without ever dropping to 1 line.
      manyProjects(24);
      store.setProjectStats('proyecto-00', ':users: 45 ([green]+25 30d[/green] · +0 24h) · :sales: 0/100 · :live: 1.0.17');
      await panel(tester, const Size(1512, 860));
      final visible24 = verifyProjectCards(tester, const Size(1512, 860));
      expect(visible24, hasLength(24));
      for (final p in visible24) {
        final c = tester.widget<ProjectCard>(find.byKey(ProjectCard.keyFor(p)));
        expect(c.effectiveStatusMaxLines, 2);
      }
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('ProjectsPanel collapses previously expanded card across both columns (accordion)', (tester) async {
      manyProjects(12);
      final dir = '${tmp.path}/projects';
      for (var i = 0; i < 12; i++) {
        final name = 'proyecto-${i.toString().padLeft(2, '0')}';
        final at = DateTime.now().subtract(Duration(hours: i + 1));
        touch('$dir/$name/README.md', at);
        touch('$dir/$name', at);
      }
      const longRich =
          ':users: 165 ([green]+86 30d[/green] · +11 24h) · :sales: 1 · :live: 1.0.25 · '
          'conversión de paywall estable en iOS y Android con seguimiento diario de retención y reseñas en tiendas · '
          '[amber]:warn: revisar capturas localizadas antes del próximo lanzamiento[/amber]';
      for (var i = 0; i < 12; i++) {
        final name = 'proyecto-${i.toString().padLeft(2, '0')}';
        if (i != 0 && i != 11) {
          store.setProjectStatus(
            name,
            'Estado breve $i.',
            updated: DateTime.now().subtract(Duration(hours: i)).millisecondsSinceEpoch,
          );
        }
      }
      store.setProjectStatus(
        'proyecto-00',
        longRich,
        updated: DateTime.now().subtract(const Duration(minutes: 5)).millisecondsSinceEpoch,
      );
      store.setProjectIcon('proyecto-00', 'phone');
      store.setProjectStatus(
        'proyecto-11',
        longRich,
        updated: DateTime.now().subtract(const Duration(hours: 12)).millisecondsSinceEpoch,
      );
      store.setProjectIcon('proyecto-11', 'game');

      const size = Size(1512, 930);
      await panel(tester, size);

      final leftFinder = find.byKey(const ValueKey('proyecto-00'));
      final rightFinder = find.byKey(const ValueKey('proyecto-11'));
      expect(leftFinder, findsOneWidget);
      expect(rightFinder, findsOneWidget);
      // Confirm they sit in opposite side columns.
      expect(tester.getRect(leftFinder).left, lessThan(400));
      expect(tester.getRect(rightFinder).left, greaterThan(800));
      expect(find.byIcon(Icons.smartphone_rounded), findsOneWidget);
      expect(find.byIcon(Icons.sports_esports_rounded), findsOneWidget);

      final collapsedLeft = tester.getRect(leftFinder).height;
      final collapsedRight = tester.getRect(rightFinder).height;

      // Tap left card -> expands.
      await tester.tap(leftFinder);
      await tester.pumpAndSettle();
      expect(tester.getRect(leftFinder).height, greaterThan(collapsedLeft + 15));
      expect(tester.getRect(rightFinder).height, closeTo(collapsedRight, 0.5));

      // Tap right card -> left card collapses automatically and right expands.
      await tester.tap(rightFinder);
      await tester.pumpAndSettle();
      expect(tester.getRect(leftFinder).height, closeTo(collapsedLeft, 0.5));
      expect(tester.getRect(rightFinder).height, greaterThan(collapsedRight + 15));

      // Hover left card -> pinned right card collapses automatically and left expands.
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await tester.pump();
      await mouse.moveTo(tester.getCenter(leftFinder));
      await tester.pumpAndSettle();
      expect(tester.getRect(leftFinder).height, greaterThan(collapsedLeft + 15));
      expect(tester.getRect(rightFinder).height, closeTo(collapsedRight, 0.5));

      // Leave left card -> both collapsed.
      await mouse.moveTo(const Offset(756, 465));
      await tester.pumpAndSettle();
      expect(tester.getRect(leftFinder).height, closeTo(collapsedLeft, 0.5));
      expect(tester.getRect(rightFinder).height, closeTo(collapsedRight, 0.5));
      await tester.pumpWidget(const SizedBox());
    });
  });
}
