import 'dart:io';

import 'package:minerva/projects/projects.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/routines/routines.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/tools/history_tools.dart';
import 'package:minerva/tools/memory_tools.dart';
import 'package:minerva/tools/skill_tools.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;
  late Store store;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-store-test');
    store = Store.memory(tmp.path);
  });

  tearDown(() {
    store.close();
    tmp.deleteSync(recursive: true);
  });

  test('history search matches any word, ignoring accents and case', () async {
    store.addMessage('user', 'Recuérdame la cita del dentista el jueves');
    store.addMessage('assistant', 'Vale, te lo recuerdo.');
    store.addMessage('user', 'Pon música de jazz');
    final tools = HistoryTools(store);
    final r = await tools.call('search_history', {'query': 'DENTISTA cita'});
    expect(r.text, contains('«dentista»'));
    expect(r.text, isNot(contains('jazz')));
    final latest = await tools.call('search_history', {'limit': 1});
    expect(latest.text, contains('jazz'));
    final around = await tools.call('search_history', {'around': 2});
    expect(around.text.split('\n'), hasLength(3));
  });

  test('memories: save, update, search, forget, essential budget and prompt', () async {
    final m = MemoryTools(store);
    expect((await m.call('remember', {'text': 'Ana prefiere el café solo', 'essential': true})).text,
        'saved memory 1');
    await m.call('remember', {'text': 'El coche es un Golf azul'});
    expect((await m.call('search_memories', {'query': 'cafe'})).text, contains('café solo'));
    await m.call('remember', {'id': 1, 'text': 'Ana prefiere el café con leche'});
    expect((await m.call('search_memories', {'query': 'café'})).text, contains('con leche'));
    expect((await m.call('search_memories', {'query': 'solo'})).text, 'no memories found');
    expect(MemoryTools.promptSection(store), contains('[1] Ana prefiere el café con leche'));
    expect(MemoryTools.promptSection(store), isNot(contains('Golf')));
    final big = 'x' * MemoryTools.essentialBudget;
    expect((await m.call('remember', {'text': big, 'essential': true})).isError, isTrue);
    expect((await m.call('forget_memory', {'id': 2})).text, 'forgot memory 2');
    expect((await m.call('search_memories', {'query': 'Golf'})).text, 'no memories found');
    expect(MemoryTools(store, readOnly: true).tools.map((t) => t.name), ['search_memories']);
  });

  test('skills: save, list, read, delete', () async {
    final dir = '${tmp.path}/skills';
    final s = SkillTools(dir);
    await s.call('save_skill', {'name': 'Pedir Pizza', 'description': 'Order a pizza.', 'body': '1. Call.'});
    expect(SkillTools.list(dir).single.name, 'pedir-pizza');
    expect(SkillTools.promptSection(dir), contains('- pedir-pizza: Order a pizza.'));
    expect((await s.call('read_skill', {'name': 'pedir pizza'})).text, contains('1. Call.'));
    expect((await s.call('delete_skill', {'name': 'pedir-pizza'})).text, 'deleted skill pedir-pizza');
    expect(SkillTools.list(dir), isEmpty);
  });

  group('routines', () {
    test('next run for each schedule type', () {
      final from = DateTime(2026, 11, 23, 17, 0); // Monday
      expect(Routines.nextRun({'type': 'once', 'at': '2026-11-23T18:00:00.000'}, from), DateTime(2026, 11, 23, 18));
      expect(Routines.nextRun({'type': 'once', 'at': '2026-11-23T16:00:00.000'}, from), isNull);
      expect(Routines.nextRun({'type': 'daily', 'time': '08:30'}, from), DateTime(2026, 11, 24, 8, 30));
      expect(
        Routines.nextRun({'type': 'daily', 'time': '08:30', 'days': [6, 7]}, from),
        DateTime(2026, 11, 28, 8, 30),
      );
      expect(Routines.nextRun({'type': 'interval', 'minutes': 30}, from), DateTime(2026, 11, 23, 17, 30));
    });

    test('a due reminder fires once; a recurring one reschedules; runs found late are missed', () async {
      var now = DateTime(2026, 11, 23, 17, 0);
      final fired = <String>[];
      final r = Routines(store: store, notify: fired.add, clock: () => now);
      final made = await r.call('routine', {
        'action': 'create',
        'name': 'Dentista',
        'prompt': 'Recuérdale la cita del dentista.',
        'schedule': {'type': 'once', 'at': '2026-11-23T17:05'},
      });
      expect(made.text, startsWith('created routine 1'));
      await r.call('routine', {
        'action': 'create',
        'name': 'Agua',
        'prompt': 'Recuérdale beber agua.',
        'schedule': {'type': 'interval', 'minutes': 60},
      });
      expect((await r.call('routine', {
        'action': 'create',
        'name': 'Tarde',
        'prompt': 'x',
        'schedule': {'type': 'once', 'at': '2026-11-23T10:00'},
      })).isError, isTrue);

      r.tick();
      expect(fired, isEmpty);
      now = DateTime(2026, 11, 23, 17, 6);
      r.tick();
      expect(fired.single, contains('Recuérdale la cita del dentista.'));
      r.tick();
      expect(fired, hasLength(1)); // a one-time reminder fires once
      expect((await r.call('list_routines', {})).text, contains('«Dentista» once at 2026-11-23 17:05 (Mon), paused'));

      now = DateTime(2026, 11, 23, 18, 1);
      r.tick();
      expect(fired.last, contains('beber agua'));
      now = DateTime(2026, 11, 24, 9, 0); // app closed overnight: missed, handed over, rescheduled
      r.tick();
      expect(fired, hasLength(3));
      expect(fired.last, startsWith('[routine missed'));
      expect(fired.last, contains('missed 14 runs, the latest due 2026-11-24 08:01 (Tue) (59 min ago)'));
      expect((await r.call('list_routines', {})).text, contains('next 2026-11-24 10:00'));

      await r.call('routine', {'action': 'update', 'id': 2, 'enabled': false});
      now = DateTime(2026, 11, 24, 12, 0);
      r.tick();
      expect(fired, hasLength(3));
      expect((await r.call('routine', {'action': 'delete', 'id': 2})).text, 'deleted routine 2');
      expect(store.db.select('SELECT * FROM routine_runs WHERE routine_id = 2'), isEmpty);
    });

    test('runs missed while closed or asleep: recorded, handed over together, run or skipped', () async {
      var now = DateTime(2026, 11, 23, 8, 0); // Monday
      final fired = <String>[];
      final r = Routines(store: store, notify: fired.add, clock: () => now);
      await r.call('routine', {
        'action': 'create',
        'name': 'Buenos días',
        'prompt': 'Recuérdale estirar.',
        'schedule': {'type': 'daily', 'time': '09:00'},
      });
      await r.call('routine', {
        'action': 'create',
        'name': 'Agua',
        'prompt': 'Recuérdale beber agua.',
        'schedule': {'type': 'interval', 'minutes': 30},
      });
      now = DateTime(2026, 11, 23, 8, 31);
      r.tick();
      expect(fired.single, '[routine 2 «Agua», due 2026-11-23 08:30 (Mon), run 1]\nRecuérdale beber agua.');

      now = DateTime(2026, 11, 23, 10, 0); // the Mac slept from 8:40 to 10:00
      r.tick();
      expect(fired, hasLength(2));
      final missed = fired.last;
      expect(
        missed,
        startsWith(
          '[routine missed: Minerva was closed or the ${HostPlatform.deviceLabel()} was asleep when these were due; '
          'it is now 2026-11-23 10:00 (Mon)]',
        ),
      );
      expect(
        missed,
        contains('- run 2: routine 1 «Buenos días», daily at 09:00, due 2026-11-23 09:00 (Mon) (1 h ago)'),
      );
      expect(
        missed,
        contains(
          '- run 3: routine 2 «Agua», every 30 min, missed 2 runs, the latest due '
          '2026-11-23 09:31 (Mon) (29 min ago)',
        ),
      );
      expect(missed, contains('call routine with action log'));
      r.tick();
      expect(fired, hasLength(2)); // rescheduled: nothing more until the next runs

      var list = (await r.call('list_routines', {})).text;
      expect(
        list,
        startsWith(
          'missed runs waiting to be run or skipped (routine log): run 2 of routine 1, run 3 of routine 2',
        ),
      );
      expect(list, contains('next 2026-11-24 09:00'));
      expect(list, contains('last: run 2, due 2026-11-23 09:00 (Mon), missed: not run or skipped yet'));

      now = DateTime(2026, 11, 23, 10, 1);
      expect((await r.call('routine', {'action': 'log', 'run': 2, 'status': 'ran'})).text, 'logged run 2 as ran');
      await r.call('routine', {'action': 'log', 'run': 3, 'status': 'skipped', 'result': 'next one is soon'});
      expect((await r.call('routine', {'action': 'log', 'run': 99, 'status': 'ran'})).isError, isTrue);
      list = (await r.call('list_routines', {})).text;
      expect(list, isNot(contains('waiting')));
      expect(list, contains('last: run 2, due 2026-11-23 09:00 (Mon), missed: ran late 2026-11-23 10:01 (Mon)'));
      final history = (await r.call('list_routines', {'id': 2})).text;
      expect(
        history,
        contains(
          'run 3, due 2026-11-23 09:31 (Mon), missed 2 runs (this is the latest): '
          'skipped 2026-11-23 10:01 (Mon) — next one is soon',
        ),
      );
      expect(history, contains('run 1, due 2026-11-23 08:30 (Mon): ran 2026-11-23 08:31 (Mon)'));

      // A one-time reminder missed while closed is handed over the same way, once.
      await r.call('routine', {
        'action': 'create',
        'name': 'Dentista',
        'prompt': 'Recuérdale la cita.',
        'schedule': {'type': 'once', 'at': '2026-11-23T17:00'},
      });
      now = DateTime(2026, 11, 23, 19, 0);
      r.tick();
      expect(fired.last, contains('when these were due')); // with the water's runs
      expect(
        fired.last,
        contains('routine 3 «Dentista», once at 2026-11-23 17:00 (Mon), due 2026-11-23 17:00 (Mon) (2 h ago)'),
      );
    });

    test('a routine with a project runs as a worker there; without one it still goes to the brain', () async {
      var now = DateTime(2026, 11, 23, 8, 0);
      final fired = <String>[];
      final started = <(String, String, String, String)>[];
      File('${tmp.path}/projects/Faro/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('Faro: a lighthouse.\n');
      var fail = false;
      final r = Routines(
        store: store,
        notify: fired.add,
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        startWorker: (title, task, {required cwd, required origin, onNoUpdate}) async {
          if (fail) throw StateError('no agent');
          started.add((title, task, cwd, origin));
          return 40 + started.length;
        },
        clock: () => now,
      );
      Future<String> create(String project) async => (await r.call('routine', {
            'action': 'create',
            'name': 'x',
            'prompt': 'x',
            'schedule': {'type': 'interval', 'minutes': 30},
            'project': project,
          }))
              .text;
      expect(await create('Nada'), 'error: no project "Nada". Projects: Faro');
      expect(await create('../projects/Faro'), startsWith('error: no project'));
      expect(await create(tmp.path), startsWith('error: no project'));

      final made = await r.call('routine', {
        'action': 'create',
        'name': 'Revisar faro',
        'prompt': 'Revisa los logs del faro.',
        'schedule': {'type': 'daily', 'time': '09:00'},
        'project': 'faro', // any case: kept with the folder's own spelling
      });
      expect(made.text, 'created routine 1; next run 2026-11-23 09:00 (Mon), as a worker in project Faro');
      await r.call('routine', {
        'action': 'create',
        'name': 'Agua',
        'prompt': 'Recuérdale beber agua.',
        'schedule': {'type': 'daily', 'time': '09:00'},
      });
      expect((await r.call('list_routines', {})).text,
          contains('1 «Revisar faro» daily at 09:00, as a worker in project Faro, next'));

      now = DateTime(2026, 11, 23, 9, 0, 30);
      r.tick();
      await Future<void>.delayed(Duration.zero);
      expect(started.single,
          ('Revisar faro', 'Revisa los logs del faro.', '${tmp.path}/projects/Faro', 'routine 1 «Revisar faro», run 1'));
      expect(fired.single, startsWith('[routine 2 «Agua»')); // no project: to the brain, as before
      expect((await r.call('list_routines', {'id': 1})).text,
          contains('run 1, due 2026-11-23 09:00 (Mon): ran 2026-11-23 09:00 (Mon) — started worker 41 in project Faro'));

      // Missed: the brain decides, and ran starts the worker then.
      now = DateTime(2026, 11, 24, 11, 0);
      r.tick();
      expect(started, hasLength(1));
      expect(fired.last, contains('runs as a worker in project Faro: routine log with status ran starts it'));
      expect((await r.call('routine', {'action': 'log', 'run': 3, 'status': 'ran'})).text,
          'logged run 3 as ran; started worker 42 in project Faro');
      expect(started.last.$4, 'routine 1 «Revisar faro», run 3');
      // Logging a run that already ran does not start it again.
      await r.call('routine', {'action': 'log', 'run': 3, 'status': 'ran', 'result': 'ok'});
      expect(started, hasLength(2));

      // A worker that can't start hands the routine to the brain.
      fail = true;
      now = DateTime(2026, 11, 25, 9, 0, 10);
      r.tick();
      await Future<void>.delayed(Duration.zero);
      expect(
          fired,
          contains('[routine 1 «Revisar faro», due 2026-11-25 09:00 (Wed), run 5; its worker in project Faro did not '
              'start: Bad state: no agent, so it comes to you]\nRevisa los logs del faro.'));
      fail = false;

      // Without its project it comes to the brain again.
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'project': ''})).text, isNot(contains('project')));
      expect(store.db.select('SELECT project FROM routines WHERE id = 1').first['project'], isNull);
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'project': 'Nada'})).isError, isTrue);
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'project': 'Faro'})).text, endsWith('as a worker in project Faro'));
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'name': 'Faro'})).text, endsWith('as a worker in project Faro'));

      // Its folder gone: the brain gets it, told why.
      Directory('${tmp.path}/projects/Faro').deleteSync(recursive: true);
      now = DateTime(2026, 11, 26, 9, 0, 10);
      r.tick();
      expect(
          fired,
          contains('[routine 1 «Faro», due 2026-11-26 09:00 (Thu), run 7; '
              'its project Faro is gone, so it comes to you]\nRevisa los logs del faro.'));
      expect(started, hasLength(2));
    });

    test('routines without workers refuse a project', () async {
      final r = Routines(store: store, notify: (_) {});
      final made = await r.call('routine', {
        'action': 'create',
        'name': 'x',
        'prompt': 'x',
        'schedule': {'type': 'interval', 'minutes': 30},
        'project': 'Faro',
      });
      expect(made.text, "error: routines can't run in a project here");
    });

    test('a routine a speaker below level 3 asked for runs at their level, and theirs alone to change', () async {
      var now = DateTime(2026, 11, 23, 8, 0); // Monday
      final fired = <String>[];
      File('${tmp.path}/projects/Faro/README.md')
        ..createSync(recursive: true)
        ..writeAsStringSync('Faro.\n');
      final r = Routines(
        store: store,
        notify: fired.add,
        projects: Projects('${tmp.path}/projects', home: tmp.path),
        startWorker: (title, task, {required cwd, required origin, onNoUpdate}) async => 1,
        clock: () => now,
      );
      final guest = (await r.call('routine', {
        'action': 'create',
        'name': 'Agua',
        'prompt': 'Recuérdale beber agua.',
        'schedule': {'type': 'daily', 'time': '09:00'},
        Routines.levelKey: 2,
      }));
      expect(guest.isError, isFalse);
      await r.call('routine', {
        'action': 'create',
        'name': 'Mía',
        'prompt': 'Lee mis correos.',
        'schedule': {'type': 'daily', 'time': '09:30'},
        Routines.levelKey: 3,
      });
      // A worker is the owner's to ask for.
      final project = await r.call('routine', {
        'action': 'create',
        'name': 'P',
        'prompt': 'x',
        'schedule': {'type': 'daily', 'time': '10:00'},
        'project': 'Faro',
        Routines.levelKey: 2,
      });
      expect(project.text, contains('only the owner'));
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'project': 'Faro', Routines.levelKey: 2})).isError, isTrue);
      // The owner's routine is not a guest's to change or delete; their own is.
      expect((await r.call('routine', {'action': 'delete', 'id': 2, Routines.levelKey: 2})).text, contains('not theirs to change'));
      expect((await r.call('routine', {'action': 'update', 'id': 2, 'enabled': false, Routines.levelKey: 1})).isError, isTrue);
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'prompt': 'Recuérdale beber agua fría.', Routines.levelKey: 2})).isError,
          isFalse);
      expect((await r.call('routine', {'action': 'update', 'id': 1, 'enabled': true, Routines.levelKey: 1})).isError, isTrue);

      now = DateTime(2026, 11, 23, 9, 0, 30);
      r.tick();
      expect(fired.last, startsWith('[routine 1 «Agua», due 2026-11-23 09:00 (Mon), run 1; level 2: '));
      expect(Routines.levelOf(fired.last), 2);
      now = DateTime(2026, 11, 23, 9, 30, 30);
      r.tick();
      expect(fired.last, startsWith('[routine 2 «Mía»'));
      expect(Routines.levelOf(fired.last), 3);
      // Missed together: the header says the lowest level among them.
      now = DateTime(2026, 11, 24, 12, 0);
      r.tick();
      expect(fired.last, startsWith('[routine missed'));
      expect(Routines.levelOf(fired.last), 2);
      // Logging a run is the routine's speaker's (or the owner's) too.
      final mine = RegExp(r'run (\d+): routine 2 «Mía»').firstMatch(fired.last)!.group(1)!;
      final theirs = RegExp(r'run (\d+): routine 1 «Agua»').firstMatch(fired.last)!.group(1)!;
      expect((await r.call('routine', {'action': 'log', 'run': int.parse(mine), 'status': 'skipped', Routines.levelKey: 2})).text,
          contains('not theirs to log'));
      expect((await r.call('routine', {'action': 'log', 'run': int.parse(theirs), 'status': 'skipped', Routines.levelKey: 2})).isError,
          isFalse);
      expect((await r.call('routine', {'action': 'snooze', 'id': 1})).isError, isTrue);
      expect(Routines.levelOf('[worker 3 «x» finished]; level 1: x'), 3);
    });

    test('missed runs of a schedule up to now', () {
      final first = DateTime(2026, 11, 23, 9, 0);
      expect(Routines.runsUntil({'type': 'interval', 'minutes': 60}, first, DateTime(2026, 11, 23, 9, 30)), (1, first));
      expect(Routines.runsUntil({'type': 'interval', 'minutes': 60}, first, DateTime(2026, 11, 23, 12, 0)), (
        4,
        DateTime(2026, 11, 23, 12, 0),
      ));
      expect(Routines.runsUntil({'type': 'daily', 'time': '09:00'}, first, DateTime(2026, 11, 25, 10, 0)), (
        3,
        DateTime(2026, 11, 25, 9, 0),
      ));
      expect(Routines.runsUntil({'type': 'once', 'at': first.toIso8601String()}, first, DateTime(2026, 11, 25)), (
        1,
        first,
      ));
    });
  });

  test('a v5 database gains the routine project/check_script/level, worker origin/kind and project_status, keeping its rows',
      () async {
    final dir = '${tmp.path}/v5';
    final old = await Store.open(dir);
    old.db.execute('''
      DROP TABLE todos;
      DROP TABLE project_status;
      ALTER TABLE workers DROP COLUMN kind;
      ALTER TABLE routines DROP COLUMN check_script;
      ALTER TABLE routines DROP COLUMN level;
      ALTER TABLE routines DROP COLUMN project;
      ALTER TABLE workers DROP COLUMN origin;
      PRAGMA user_version = 5;
    ''');
    old.db.execute("INSERT INTO routines(name, prompt, schedule, created) VALUES ('Agua', 'x', '{}', 1)");
    old.close();
    final s = await Store.open(dir);
    expect(s.db.select('PRAGMA user_version').first.values.first, 16);
    final r = s.db.select('SELECT name, project, level, check_script FROM routines').single;
    expect((r['name'], r['project'], r['level'], r['check_script']), ('Agua', null, null, null));
    expect(s.db.select('SELECT origin, kind FROM workers'), isEmpty);
    expect(s.projectStatuses(), isEmpty);
    expect(s.projectStats(), isEmpty);
    expect(s.projectIcons(), isEmpty);
    s.close();
  });

  test('a v10 database gains project_status.icon and stats keeping existing statuses intact', () async {
    final dir = '${tmp.path}/v10';
    final old = await Store.open(dir);
    old.setProjectStatus('Minerva', 'Estado previo.', updated: 12345);
    old.db.execute('''
      ALTER TABLE project_status DROP COLUMN stats;
      ALTER TABLE project_status DROP COLUMN icon;
      PRAGMA user_version = 10;
    ''');
    old.close();
    final s = await Store.open(dir);
    expect(s.db.select('PRAGMA user_version').first.values.first, 16);
    expect(s.projectStatus('minerva'), 'Estado previo.');
    expect(s.projectIcon('minerva'), isNull);
    expect(s.projectStatsFor('minerva'), isNull);
    s.setProjectIcon('minerva', 'ai');
    s.setProjectStats('minerva', ':users: 42');
    expect(s.projectStatus('minerva'), 'Estado previo.');
    expect(s.projectIcon('Minerva'), 'ai');
    expect(s.projectStatsFor('Minerva'), ':users: 42');
    s.close();
  });

  test('a v11 database gains project_status.stats keeping existing status and icon intact', () async {
    final dir = '${tmp.path}/v11';
    final old = await Store.open(dir);
    old.setProjectStatus('Arca', 'Desplegado en vps3.', updated: 54321);
    old.setProjectIcon('Arca', 'phone');
    old.db.execute('''
      ALTER TABLE project_status DROP COLUMN stats;
      PRAGMA user_version = 11;
    ''');
    old.close();
    final s = await Store.open(dir);
    expect(s.db.select('PRAGMA user_version').first.values.first, 16);
    expect(s.projectStatus('arca'), 'Desplegado en vps3.');
    expect(s.projectIcon('arca'), 'phone');
    expect(s.projectStatsFor('arca'), isNull);
    s.setProjectStats('arca', ':users: 45 ([green]+29 30d[/green])');
    expect(s.projectStatus('arca'), 'Desplegado en vps3.');
    expect(s.projectStatuses()['arca']?.updated, DateTime.fromMillisecondsSinceEpoch(54321));
    expect(s.projectIcon('arca'), 'phone');
    expect(s.projectStatsFor('Arca'), ':users: 45 ([green]+29 30d[/green])');
    s.close();
  });

  test('project_status saves, updates case-insensitively and clears one-line project statuses', () {
    expect(store.projectStatus('Casa'), isNull);
    expect(store.projectStatuses(), isEmpty);

    store.setProjectStatus('Casa', 'Presupuesto del baño aprobado.', updated: 1000);
    expect(store.projectStatus('casa'), 'Presupuesto del baño aprobado.');
    final all = store.projectStatuses();
    expect(all['casa']?.status, 'Presupuesto del baño aprobado.');
    expect(all['casa']?.updated, DateTime.fromMillisecondsSinceEpoch(1000));

    store.setProjectStatus('casa', 'Obra terminada.', updated: 2000);
    expect(store.projectStatus('Casa'), 'Obra terminada.');

    store.setProjectStatus('Casa', '   ');
    expect(store.projectStatus('Casa'), isNull);
    expect(store.projectStatuses(), isEmpty);
  });

  test('project icons persist independently of project statuses', () {
    // Setting icon alone keeps status empty/null and does not pollute projectStatuses().
    store.setProjectIcon('Casa', 'home');
    expect(store.projectIcon('casa'), 'home');
    expect(store.projectIcons(), {'casa': 'home'});
    expect(store.projectStatus('Casa'), isNull);
    expect(store.projectStatuses(), isEmpty);

    // Updating status preserves the icon.
    store.setProjectStatus('Casa', 'Reforma lista.', updated: 5000);
    expect(store.projectStatus('Casa'), 'Reforma lista.');
    expect(store.projectIcon('Casa'), 'home');

    // Changing icon preserves status and timestamp.
    store.setProjectIcon('casa', 'rocket');
    expect(store.projectIcon('Casa'), 'rocket');
    expect(store.projectStatuses()['casa'], (
      status: 'Reforma lista.',
      updated: DateTime.fromMillisecondsSinceEpoch(5000),
    ));

    // Clearing status keeps the icon intact.
    store.setProjectStatus('Casa', '');
    expect(store.projectStatus('Casa'), isNull);
    expect(store.projectStatuses(), isEmpty);
    expect(store.projectIcon('Casa'), 'rocket');

    // Re-adding status then resetting icon to folder/empty preserves status.
    store.setProjectStatus('Casa', 'Con muebles.', updated: 6000);
    store.setProjectIcon('Casa', 'folder');
    expect(store.projectIcon('Casa'), isNull);
    expect(store.projectIcons(), isEmpty);
    expect(store.projectStatus('Casa'), 'Con muebles.');

    // Clearing both removes the row cleanly.
    store.setProjectStatus('Casa', null);
    expect(store.db.select('SELECT * FROM project_status'), isEmpty);
  });

  test('project stats persist independently of status, timestamp and icon', () {
    // Setting stats alone does not pollute projectStatuses() or projectIcons().
    store.setProjectStats('Arca', ':users: 45 · :sales: 0/100');
    expect(store.projectStatsFor('arca'), ':users: 45 · :sales: 0/100');
    expect(store.projectStats(), {'arca': ':users: 45 · :sales: 0/100'});
    expect(store.projectStatus('Arca'), isNull);
    expect(store.projectStatuses(), isEmpty);
    expect(store.projectIcon('Arca'), isNull);

    // Updating status preserves stats, and updating stats preserves status + timestamp + icon.
    store.setProjectStatus('Arca', 'Paywall actualizado.', updated: 8000);
    store.setProjectIcon('Arca', 'phone');
    expect(store.projectStatsFor('Arca'), ':users: 45 · :sales: 0/100');
    expect(store.projectStatus('Arca'), 'Paywall actualizado.');
    expect(store.projectIcon('Arca'), 'phone');

    store.setProjectStats('arca', ':users: 50 · :sales: 1/100');
    expect(store.projectStatsFor('Arca'), ':users: 50 · :sales: 1/100');
    expect(store.projectStatuses()['arca'], (
      status: 'Paywall actualizado.',
      updated: DateTime.fromMillisecondsSinceEpoch(8000),
    ));
    expect(store.projectIcon('Arca'), 'phone');

    // Clearing status keeps stats and icon; resetting icon keeps stats; clearing stats removes row.
    store.setProjectStatus('Arca', '');
    expect(store.projectStatus('Arca'), isNull);
    expect(store.projectStatsFor('Arca'), ':users: 50 · :sales: 1/100');
    expect(store.projectIcon('Arca'), 'phone');

    store.setProjectIcon('Arca', 'folder');
    expect(store.projectIcon('Arca'), isNull);
    expect(store.projectStatsFor('Arca'), ':users: 50 · :sales: 1/100');

    store.setProjectStats('Arca', '  ');
    expect(store.projectStatsFor('Arca'), isNull);
    expect(store.projectStats(), isEmpty);
    expect(store.db.select('SELECT * FROM project_status'), isEmpty);
  });
}
