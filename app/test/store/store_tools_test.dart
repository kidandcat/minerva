import 'dart:io';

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
    expect((await m.call('remember', {'text': 'Jairo prefiere el café solo', 'essential': true})).text,
        'saved memory 1');
    await m.call('remember', {'text': 'El coche es un Golf azul'});
    expect((await m.call('search_memories', {'query': 'cafe'})).text, contains('café solo'));
    await m.call('remember', {'id': 1, 'text': 'Jairo prefiere el café con leche'});
    expect((await m.call('search_memories', {'query': 'café'})).text, contains('con leche'));
    expect((await m.call('search_memories', {'query': 'solo'})).text, 'no memories found');
    expect(MemoryTools.promptSection(store), contains('[1] Jairo prefiere el café con leche'));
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
      final made = await r.call('create_routine', {
        'name': 'Dentista',
        'prompt': 'Recuérdale la cita del dentista.',
        'schedule': {'type': 'once', 'at': '2026-11-23T17:05'},
      });
      expect(made.text, startsWith('created routine 1'));
      await r.call('create_routine', {
        'name': 'Agua',
        'prompt': 'Recuérdale beber agua.',
        'schedule': {'type': 'interval', 'minutes': 60},
      });
      expect((await r.call('create_routine', {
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

      await r.call('update_routine', {'id': 2, 'enabled': false});
      now = DateTime(2026, 11, 24, 12, 0);
      r.tick();
      expect(fired, hasLength(3));
      expect((await r.call('delete_routine', {'id': 2})).text, 'deleted routine 2');
      expect(store.db.select('SELECT * FROM routine_runs WHERE routine_id = 2'), isEmpty);
    });

    test('runs missed while closed or asleep: recorded, handed over together, run or skipped', () async {
      var now = DateTime(2026, 11, 23, 8, 0); // Monday
      final fired = <String>[];
      final r = Routines(store: store, notify: fired.add, clock: () => now);
      await r.call('create_routine', {
        'name': 'Buenos días',
        'prompt': 'Recuérdale estirar.',
        'schedule': {'type': 'daily', 'time': '09:00'},
      });
      await r.call('create_routine', {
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
          '[routine missed: Minerva was closed or the Mac was asleep when these were due; '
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
      expect(missed, contains('log_routine_run'));
      r.tick();
      expect(fired, hasLength(2)); // rescheduled: nothing more until the next runs

      var list = (await r.call('list_routines', {})).text;
      expect(
        list,
        startsWith(
          'missed runs waiting to be run or skipped (log_routine_run): run 2 of routine 1, run 3 of routine 2',
        ),
      );
      expect(list, contains('next 2026-11-24 09:00'));
      expect(list, contains('last: run 2, due 2026-11-23 09:00 (Mon), missed: not run or skipped yet'));

      now = DateTime(2026, 11, 23, 10, 1);
      expect((await r.call('log_routine_run', {'run': 2, 'status': 'ran'})).text, 'logged run 2 as ran');
      await r.call('log_routine_run', {'run': 3, 'status': 'skipped', 'result': 'next one is soon'});
      expect((await r.call('log_routine_run', {'run': 99, 'status': 'ran'})).isError, isTrue);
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
      await r.call('create_routine', {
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
}
