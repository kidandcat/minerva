import 'dart:async';
import 'dart:convert';

import 'package:sqlite3/sqlite3.dart' show Row;

import '../mcp/display_mcp_server.dart';
import '../projects/projects.dart';
import '../store/store.dart';
import '../tools/history_tools.dart' show formatStamp;
import '../tools/tool_provider.dart';

/// Routines and reminders: a prompt that Minerva hands to the brain at a set time ("recuérdame
/// a las cinco…", "cada mañana a las ocho…"). They run while the app is open. Every run is kept
/// in `routine_runs`; runs that fell due while Minerva was closed or the Mac was asleep are found
/// at the next start or wake, recorded as missed and handed to the brain together, which runs or
/// skips each one (only the latest of a routine's missed runs) and logs it with log_routine_run.
/// A routine with a project runs as a worker in that project instead (its prompt the task, its
/// name the title), and the worker's report reaches the brain marked as that run's.
class Routines extends ToolProvider {
  Routines({required this.store, required this.notify, this.projects, this.startWorker, DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final Store store;

  /// Hands the routine's prompt to the main brain (queued until it is free).
  final void Function(String text) notify;

  /// The projects a routine can run in (null: routines can't have one).
  final Projects? projects;

  /// Starts a worker in the folder [cwd]; [origin] goes with its report. Returns its id.
  final Future<int> Function(String title, String task, {required String cwd, required String origin})? startWorker;
  final DateTime Function() _clock;
  Timer? _timer;

  /// A run found later than this after its time (the app was closed or the Mac asleep) is missed:
  /// the brain decides whether it still makes sense, instead of it just running.
  static const missedAfter = Duration(minutes: 2);

  /// Runs kept per routine in the history.
  static const historyLimit = 100;

  static const _scheduleSchema = {
    'type': 'object',
    'description': 'One of: {"type":"once","at":"2026-11-24T08:30"} (local time); '
        '{"type":"daily","time":"08:30","days":[1,2,3,4,5]} (days 1=Monday … 7=Sunday, omit for '
        'every day); {"type":"interval","minutes":60}.',
    'properties': {
      'type': {
        'type': 'string',
        'enum': ['once', 'daily', 'interval'],
      },
      'at': {'type': 'string'},
      'time': {'type': 'string'},
      'days': {
        'type': 'array',
        'items': {'type': 'integer'},
      },
      'minutes': {'type': 'integer'},
    },
    'required': ['type'],
  };

  static const _projectProperty = {
    'type': 'string',
    'description': 'Optional: a project\'s folder name (see Projects). Each run then starts a background worker '
        'in that project, with the prompt as its task and the name as its title, instead of a "[routine" '
        'message to you; its report comes to you as a "[worker" message started by the routine. Write the '
        'prompt as a complete task for the worker.',
  };

  @override
  final List<McpTool> tools = const [
    McpTool(
      'create_routine',
      'Create a reminder or a routine: at the scheduled time you receive a "[routine" message with '
          'the prompt and act on it (say a reminder aloud, check something, start a worker...). '
          'Write the prompt as an instruction to yourself, with everything needed. Runs that fall due '
          'while Minerva is closed or the Mac sleeps come later as a "[routine missed" message.',
      {
        'type': 'object',
        'properties': {
          'name': {'type': 'string', 'description': 'A few words, in the user\'s language, for the user.'},
          'prompt': {'type': 'string'},
          'schedule': _scheduleSchema,
          'project': _projectProperty,
        },
        'required': ['name', 'prompt', 'schedule'],
      },
    ),
    McpTool(
      'list_routines',
      'List routines and reminders with their schedule, next run and last run (ran, missed or '
          'skipped), and the missed runs still waiting to be run or skipped. With id: that routine\'s '
          'run history.',
      {
        'type': 'object',
        'properties': {
          'id': {'type': 'integer'},
        },
      },
    ),
    McpTool(
      'log_routine_run',
      'Record what you did with a routine run (its run number is in the "[routine" message). '
          'Required after a "[routine missed" message, for each run: status ran (you did it now) or '
          'skipped (it no longer makes sense); for a routine with a project, ran starts its worker now. '
          'Optional after an on-time run, to note a result or a failure.',
      {
        'type': 'object',
        'properties': {
          'run': {'type': 'integer'},
          'status': {
            'type': 'string',
            'enum': ['ran', 'skipped'],
          },
          'result': {'type': 'string', 'description': 'A short note: what came of it, or why it was skipped.'},
        },
        'required': ['run', 'status'],
      },
    ),
    McpTool(
      'update_routine',
      'Change a routine: name, prompt, schedule, project ("" removes it: it comes to you again), or '
          'enabled (false pauses it).',
      {
        'type': 'object',
        'properties': {
          'id': {'type': 'integer'},
          'name': {'type': 'string'},
          'prompt': {'type': 'string'},
          'schedule': _scheduleSchema,
          'project': _projectProperty,
          'enabled': {'type': 'boolean'},
        },
        'required': ['id'],
      },
    ),
    McpTool(
      'delete_routine',
      'Delete a routine or reminder.',
      {
        'type': 'object',
        'properties': {
          'id': {'type': 'integer'},
        },
        'required': ['id'],
      },
    ),
  ];

  void start() {
    tick();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => tick());
  }

  void dispose() => _timer?.cancel();

  /// The level of a routine run's turn, from its "[routine" message: the level of who asked for
  /// it, when it was below 3 ([levelKey] in the tool's arguments, set by the assistant); else 3.
  static int levelOf(String message) {
    final m = _levelMark.firstMatch(message.split('\n').first);
    return m == null ? 3 : int.parse(m.group(1)!);
  }

  static final _levelMark = RegExp(r'^\[routine\b.*; level ([0-2]): ');

  /// The argument the assistant adds to create_routine, update_routine and delete_routine: the
  /// level of the turn's speaker. Not in the schemas: the brain does not set it.
  static const levelKey = '_speaker_level';

  /// The tools that get [levelKey].
  static const levelTools = {'create_routine', 'update_routine', 'delete_routine'};

  static String _levelNote(int? level) =>
      level == null || level >= 3 ? '' : '; level $level: asked for by a level $level speaker, so this run is level $level too';

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    final id = (args['id'] as num?)?.toInt();
    final caller = (args[levelKey] as num?)?.toInt() ?? 3;
    if (id != null && caller < 3 && (name == 'update_routine' || name == 'delete_routine')) {
      final r = store.db.select('SELECT level FROM routines WHERE id = ?', [id]).firstOrNull;
      if (r != null && ((r['level'] as int?) ?? 3) > caller) {
        return ToolResult.error('error: routine $id is not theirs to change (a level $caller speaker asked)');
      }
    }
    switch (name) {
      case 'create_routine':
        final routineName = (args['name'] as String? ?? '').trim();
        final prompt = (args['prompt'] as String? ?? '').trim();
        if (routineName.isEmpty || prompt.isEmpty) {
          return const ToolResult.error('error: name and prompt are required');
        }
        final schedule = _schedule(args['schedule']);
        if (schedule is String) return ToolResult.error('error: $schedule');
        final (project, bad) = _project(args['project']);
        if (bad != null) return ToolResult.error('error: $bad');
        if (project != null && caller < 3) {
          return const ToolResult.error('error: a routine with a project starts a worker: only the owner can ask for one');
        }
        final next = nextRun(schedule as Map<String, dynamic>, _clock());
        if (next == null) return const ToolResult.error('error: that time is already past');
        store.db.execute(
          'INSERT INTO routines(name, prompt, schedule, next_run, created, project, level) VALUES (?, ?, ?, ?, ?, ?, ?)',
          [routineName, prompt, jsonEncode(schedule), next.millisecondsSinceEpoch, Store.now(), project, caller < 3 ? caller : null],
        );
        return ToolResult('created routine ${store.db.lastInsertRowId}; next run ${formatStamp(next)}'
            '${project == null ? '' : ', as a worker in project $project'}');
      case 'list_routines':
        return id == null ? ToolResult(_list()) : _history(id);
      case 'log_routine_run':
        return await _log(args);
      case 'update_routine':
        if (id == null) return const ToolResult.error('error: id is required');
        return _update(id, args);
      case 'delete_routine':
        if (id == null) return const ToolResult.error('error: id is required');
        store.db.execute('DELETE FROM routines WHERE id = ?', [id]);
        return store.db.updatedRows > 0
            ? ToolResult('deleted routine $id')
            : ToolResult.error('error: no routine $id');
    }
    return ToolResult.error('error: unknown tool $name');
  }

  ToolResult _update(int id, Map<String, dynamic> args) {
    final rows = store.db.select('SELECT * FROM routines WHERE id = ?', [id]);
    if (rows.isEmpty) return ToolResult.error('error: no routine $id');
    final r = rows.first;
    var schedule = jsonDecode(r['schedule'] as String) as Map<String, dynamic>;
    if (args['schedule'] != null) {
      final s = _schedule(args['schedule']);
      if (s is String) return ToolResult.error('error: $s');
      schedule = s as Map<String, dynamic>;
    }
    var project = r['project'] as String?;
    if (args['project'] != null) {
      final (p, bad) = _project(args['project']);
      if (bad != null) return ToolResult.error('error: $bad');
      if (p != null && ((args[levelKey] as num?)?.toInt() ?? 3) < 3) {
        return const ToolResult.error('error: a routine with a project starts a worker: only the owner can ask for one');
      }
      project = p;
    }
    final enabled = (args['enabled'] as bool?) ?? r['enabled'] == 1;
    final next = enabled ? nextRun(schedule, _clock()) : null;
    if (enabled && next == null) return const ToolResult.error('error: that time is already past');
    store.db.execute(
      'UPDATE routines SET name = ?, prompt = ?, schedule = ?, enabled = ?, next_run = ?, project = ? WHERE id = ?',
      [
        (args['name'] as String?)?.trim() ?? r['name'],
        (args['prompt'] as String?)?.trim() ?? r['prompt'],
        jsonEncode(schedule),
        enabled ? 1 : 0,
        next?.millisecondsSinceEpoch,
        project,
        id,
      ],
    );
    return ToolResult('updated routine $id${next == null ? ' (paused)' : '; next run ${formatStamp(next)}'}'
        '${project == null ? '' : ', as a worker in project $project'}');
  }

  /// Validates a routine's project: the folder name of a project (its own spelling), null when
  /// [raw] is empty, or an error message.
  (String?, String?) _project(Object? raw) {
    final name = '${raw ?? ''}'.trim();
    if (name.isEmpty) return (null, null);
    final p = projects;
    if (p == null || startWorker == null) return (null, 'routines can\'t run in a project here');
    final path = name.contains('/') || name.startsWith('.') || name.startsWith('~') ? null : p.resolve(name);
    if (path == null || !path.startsWith('${p.dir}/')) {
      return (null, 'no project "$name". Projects: ${p.list().map((e) => e.name).join(', ')}');
    }
    return (path.substring(p.dir.length + 1), null);
  }

  /// The folder of a routine's [project] to run its worker in; null when it has none or the
  /// folder is gone.
  String? _projectDir(String? project) {
    final p = projects;
    if (project == null || p == null || startWorker == null) return null;
    final path = p.resolve(project);
    return path != null && path.startsWith('${p.dir}/') ? path : null;
  }

  /// Starts the worker of routine [r] (with a project, in [cwd]) for [run], and notes it on the
  /// run. If it can't start, the routine's prompt goes to the brain instead. Returns the note.
  Future<String> _work(Row r, int run, String cwd, {required String due}) async {
    String note;
    try {
      final wid = await startWorker!(r['name'] as String, r['prompt'] as String,
          cwd: cwd, origin: 'routine ${r['id']} «${r['name']}», run $run');
      note = 'started worker $wid in project ${r['project']}';
    } catch (e) {
      note = 'its worker in project ${r['project']} did not start: $e';
      notify('[routine ${r['id']} «${r['name']}», due $due, run $run; $note, so it comes to you'
          '${_levelNote(r['level'] as int?)}]\n${r['prompt']}');
    }
    store.db.execute('UPDATE routine_runs SET result = ? WHERE id = ?', [note, run]);
    return note;
  }

  String _list() {
    final rows = store.db.select('SELECT * FROM routines ORDER BY enabled DESC, next_run');
    if (rows.isEmpty) return 'no routines';
    final waiting = store.db.select("SELECT * FROM routine_runs WHERE status = 'missed' ORDER BY id");
    return [
      if (waiting.isNotEmpty)
        'missed runs waiting to be run or skipped (log_routine_run): '
            '${waiting.map((w) => 'run ${w['id']} of routine ${w['routine_id']}').join(', ')}',
      ...rows.map((r) {
        final next = r['next_run'] as int?;
        final last = store.db.select(
            'SELECT * FROM routine_runs WHERE routine_id = ? ORDER BY id DESC LIMIT 1', [r['id']]);
        return '${r['id']} «${r['name']}» ${describe(jsonDecode(r['schedule'] as String) as Map<String, dynamic>)}'
            '${r['project'] == null ? '' : ', as a worker in project ${r['project']}'}'
            '${r['enabled'] == 1 && next != null ? ', next ${formatStamp(DateTime.fromMillisecondsSinceEpoch(next))}' : ', paused'}'
            '${last.isEmpty ? '' : '\n  last: ${describeRun(last.first)}'}'
            '\n  prompt: ${r['prompt']}';
      }),
    ].join('\n');
  }

  ToolResult _history(int id) {
    final r = store.db.select('SELECT name FROM routines WHERE id = ?', [id]);
    if (r.isEmpty) return ToolResult.error('error: no routine $id');
    final runs = store.db.select(
        'SELECT * FROM routine_runs WHERE routine_id = ? ORDER BY id DESC LIMIT 20', [id]);
    return ToolResult('routine $id «${r.first['name']}», latest runs first:\n'
        '${runs.isEmpty ? 'no runs yet' : runs.map(describeRun).join('\n')}');
  }

  Future<ToolResult> _log(Map<String, dynamic> args) async {
    final run = (args['run'] as num?)?.toInt();
    final status = args['status'];
    if (run == null || (status != 'ran' && status != 'skipped')) {
      return const ToolResult.error('error: run and status (ran or skipped) are required');
    }
    final was = store.db.select(
        'SELECT u.status, u.due, r.* FROM routine_runs u JOIN routines r ON r.id = u.routine_id WHERE u.id = ?',
        [run]).firstOrNull;
    final result = (args['result'] as String?)?.trim();
    store.db.execute(
      'UPDATE routine_runs SET status = ?, at = ?, result = coalesce(?, result) WHERE id = ?',
      [status, _clock().millisecondsSinceEpoch, result == null || result.isEmpty ? null : result, run],
    );
    if (store.db.updatedRows == 0) return ToolResult.error('error: no run $run');
    // A missed run of a routine with a project is run by its worker, started now.
    if (status == 'ran' && was != null && was['status'] == 'missed' && was['project'] != null) {
      final cwd = _projectDir(was['project'] as String);
      if (cwd == null) {
        return ToolResult('logged run $run as ran, but its project ${was['project']} is gone: do what its '
            'prompt says yourself');
      }
      final due = formatStamp(DateTime.fromMillisecondsSinceEpoch(was['due'] as int));
      return ToolResult('logged run $run as ran; ${await _work(was, run, cwd, due: due)}');
    }
    return ToolResult('logged run $run as $status');
  }

  /// "run 12, due 2026-11-28 09:00 (Sat), missed 3 runs: skipped 2026-11-28 10:01 (Sat) — too late".
  static String describeRun(Row run) {
    final missed = run['missed'] as int;
    final at = formatStamp(DateTime.fromMillisecondsSinceEpoch(run['at'] as int));
    return 'run ${run['id']}, due ${formatStamp(DateTime.fromMillisecondsSinceEpoch(run['due'] as int))}'
        '${missed == 0 ? '' : missed == 1 ? ', missed' : ', missed $missed runs (this is the latest)'}: '
        '${switch (run['status']) {
          'ran' => missed == 0 ? 'ran $at' : 'ran late $at',
          'skipped' => 'skipped $at',
          _ => 'not run or skipped yet (found $at)',
        }}'
        '${run['result'] == null ? '' : ' — ${run['result']}'}';
  }

  /// Fires every due routine and schedules its next run. Runs found late (Minerva was closed or
  /// the Mac asleep) are recorded as missed and handed to the brain in one message to run or skip;
  /// of a routine that missed several, only the latest.
  void tick() {
    final now = _clock();
    final due = store.db.select(
      'SELECT * FROM routines WHERE enabled = 1 AND next_run IS NOT NULL AND next_run <= ? ORDER BY next_run',
      [now.millisecondsSinceEpoch],
    );
    final missed = <String>[];
    var missedLevel = 3;
    for (final r in due) {
      final id = r['id'] as int;
      final schedule = jsonDecode(r['schedule'] as String) as Map<String, dynamic>;
      final (count, dueAt) = runsUntil(schedule, DateTime.fromMillisecondsSinceEpoch(r['next_run'] as int), now);
      final once = schedule['type'] == 'once';
      final next = once ? null : nextRun(schedule, now);
      final late = count > 1 || now.difference(dueAt) > missedAfter;
      store.db.execute('UPDATE routines SET next_run = ?, enabled = ?, last_run = ? WHERE id = ?',
          [next?.millisecondsSinceEpoch, once ? 0 : 1, now.millisecondsSinceEpoch, id]);
      store.db.execute(
        'INSERT INTO routine_runs(routine_id, due, at, status, missed) VALUES (?, ?, ?, ?, ?)',
        [id, dueAt.millisecondsSinceEpoch, now.millisecondsSinceEpoch, late ? 'missed' : 'ran', late ? count : 0],
      );
      final run = store.db.lastInsertRowId;
      store.db.execute(
        'DELETE FROM routine_runs WHERE routine_id = ? AND id NOT IN '
        '(SELECT id FROM routine_runs WHERE routine_id = ? ORDER BY id DESC LIMIT ?)',
        [id, id, historyLimit],
      );
      final project = r['project'] as String?;
      final cwd = _projectDir(project);
      if (late) {
        final where = project == null
            ? ''
            : cwd == null
                ? '\n  its project $project is gone: if you run it, do it yourself'
                : '\n  runs as a worker in project $project: log_routine_run with status ran starts it';
        missed.add('- run $run: routine $id «${r['name']}», ${describe(schedule)}, '
            '${count > 1 ? 'missed $count runs, the latest due' : 'due'} ${formatStamp(dueAt)} '
            '(${_span(now.difference(dueAt))} ago)$where${_levelNote(r['level'] as int?)}\n  prompt: ${r['prompt']}');
        final level = r['level'] as int?;
        if (level != null && level < missedLevel) missedLevel = level;
      } else if (cwd != null) {
        unawaited(_work(r, run, cwd, due: formatStamp(dueAt)));
      } else {
        notify('[routine $id «${r['name']}», due ${formatStamp(dueAt)}, run $run'
            '${project == null ? '' : '; its project $project is gone, so it comes to you'}'
            '${_levelNote(r['level'] as int?)}]\n${r['prompt']}');
      }
    }
    if (missed.isEmpty) return;
    notify('[routine missed: Minerva was closed or the Mac was asleep when ${missed.length == 1 ? 'this was' : 'these were'} '
        'due; it is now ${formatStamp(now)}${_levelNote(missedLevel)}]\n'
        'For each one, decide whether it still makes sense now, given its prompt, its time and how late it is '
        '(a morning reminder still does at 10:00, not at 18:00; something tied to a moment that has passed does not). '
        'If it does, do what its prompt says now; if not, skip it. Then call log_routine_run with its run and '
        'status ran or skipped. A skipped run needs no words unless the user would want to know.\n'
        '${missed.join('\n')}');
  }

  /// The runs of [s] due from [first] (itself due) up to [now]: how many, and the latest.
  static (int, DateTime) runsUntil(Map<String, dynamic> s, DateTime first, DateTime now) {
    if (s['type'] == 'interval') {
      final step = Duration(minutes: s['minutes'] as int);
      final n = now.isAfter(first) ? now.difference(first).inMicroseconds ~/ step.inMicroseconds : 0;
      return (n + 1, first.add(step * n));
    }
    var count = 1;
    var last = first;
    for (var next = nextRun(s, last); next != null && !next.isAfter(now) && count < 10000; next = nextRun(s, last)) {
      count++;
      last = next;
    }
    return (count, last);
  }

  /// "3 min", "1 h 5 min", "2 days 4 h".
  static String _span(Duration d) {
    if (d.inDays > 0) return '${d.inDays} day${d.inDays == 1 ? '' : 's'}${d.inHours % 24 == 0 ? '' : ' ${d.inHours % 24} h'}';
    if (d.inHours > 0) return '${d.inHours} h${d.inMinutes % 60 == 0 ? '' : ' ${d.inMinutes % 60} min'}';
    return '${d.inMinutes} min';
  }

  /// Validates a schedule; returns the normalised map, or an error message.
  static Object _schedule(Object? raw) {
    if (raw is! Map) return 'schedule is required';
    final s = Map<String, dynamic>.from(raw);
    switch (s['type']) {
      case 'once':
        final at = DateTime.tryParse('${s['at']}');
        if (at == null) return 'once needs "at" like 2026-11-24T08:30';
        return {'type': 'once', 'at': at.toIso8601String()};
      case 'daily':
        final m = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch('${s['time']}');
        if (m == null || int.parse(m.group(1)!) > 23 || int.parse(m.group(2)!) > 59) {
          return 'daily needs "time" like 08:30';
        }
        final days = (s['days'] as List?)?.map((d) => (d as num).toInt()).where((d) => d >= 1 && d <= 7).toSet().toList()
          ?..sort();
        return {
          'type': 'daily',
          'time': '${m.group(1)!.padLeft(2, '0')}:${m.group(2)}',
          if (days != null && days.isNotEmpty && days.length < 7) 'days': days,
        };
      case 'interval':
        final minutes = (s['minutes'] as num?)?.toInt();
        if (minutes == null || minutes < 1) return 'interval needs "minutes" ≥ 1';
        return {'type': 'interval', 'minutes': minutes};
    }
    return 'schedule type must be once, daily or interval';
  }

  /// The first run strictly after [from], or null when there is none.
  static DateTime? nextRun(Map<String, dynamic> s, DateTime from) {
    switch (s['type']) {
      case 'once':
        final at = DateTime.parse(s['at'] as String);
        return at.isAfter(from) ? at : null;
      case 'daily':
        final parts = (s['time'] as String).split(':').map(int.parse).toList();
        final days = (s['days'] as List?)?.cast<int>();
        for (var i = 0; i <= 7; i++) {
          final d = DateTime(from.year, from.month, from.day + i, parts[0], parts[1]);
          if (!d.isAfter(from)) continue;
          if (days == null || days.contains(d.weekday)) return d;
        }
        return null;
      case 'interval':
        return from.add(Duration(minutes: s['minutes'] as int));
    }
    return null;
  }

  static String describe(Map<String, dynamic> s) => switch (s['type']) {
        'once' => 'once at ${formatStamp(DateTime.parse(s['at'] as String))}',
        'daily' => 'daily at ${s['time']}${s['days'] == null ? '' : ' on days ${(s['days'] as List).join(',')}'}',
        'interval' => 'every ${s['minutes']} min',
        _ => '?',
      };
}
