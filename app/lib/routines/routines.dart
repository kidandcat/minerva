import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:sqlite3/sqlite3.dart' show Row;

import '../brain/untrusted.dart';
import '../app/host_platform.dart';
import '../mcp/display_mcp_server.dart';
import '../projects/projects.dart';
import '../store/job_locks.dart';
import '../store/store.dart';
import '../tools/command_tools.dart';
import '../tools/history_tools.dart' show formatStamp;
import '../tools/tool_provider.dart';
import '../vault/vault.dart';

/// Routines and reminders: a prompt that Minerva hands to the brain at a set time ("recuérdame
/// a las cinco…", "cada mañana a las ocho…"). They run while the app is open. Every run is kept
/// in `routine_runs`; runs that fell due while Minerva was closed or the Mac was asleep are found
/// at the next start or wake, recorded as missed and handed to the brain together, which runs or
/// skips each one (only the latest of a routine's missed runs) and logs it with the routine tool's log action.
/// A routine with a project runs as a worker in that project instead (its prompt the task, its
/// name the title), and the worker's report reaches the brain marked as that run's, unless the
/// worker calls `routine_no_update` to end silently. A routine can also have a `check_script`
/// (local zsh command) that runs before waking the LLM and skips the run at 0 tokens when it
/// returns `{"wakeAgent": false}`, empty stdout, or exit code 10.
class Routines extends ToolProvider {
  Routines({
    required this.store,
    required this.notify,
    this.projects,
    this.startWorker,
    this.vault,
    this.protect = const [],
    this.locks,
    this.holdBrainTurnLock = false,
    this.checkTimeout = const Duration(seconds: 60),
    String? home,
    DateTime Function()? clock,
    HostOs? os,
  })  : _os = os,
        _home = home ?? HostPlatform.homeDir(),
        _clock = clock ?? DateTime.now,
        tools = toolsFor(os);

  final Store store;

  /// Hands the routine's prompt to the main brain (queued until it is free).
  final void Function(String text) notify;

  /// The projects a routine can run in (null: routines can't have one).
  final Projects? projects;

  /// Starts a worker in the folder [cwd]; [origin] goes with its report. [onNoUpdate] lets a
  /// routine worker finish silently without waking the main brain. Returns its id.
  final Future<int> Function(
    String title,
    String task, {
    required String cwd,
    required String origin,
    void Function(int workerId, String reason)? onNoUpdate,
  })? startWorker;

  /// Used to substitute vault placeholders in `check_script` and scrub secrets from its output
  /// before passing context to the brain.
  final Vault? vault;

  /// Minerva's protected files, refused in `check_script`.
  final List<String> protect;

  /// Optional persistent job locks tracker for in-flight routine runs.
  final JobLocks? locks;

  /// When true, routine runs handed directly to the main brain keep their `routine_run` lock
  /// until the brain turn completes (released by the host, e.g. `Assistant`).
  final bool holdBrainTurnLock;

  /// Maximum duration of a routine's `check_script` before it is killed and woken as failed.
  final Duration checkTimeout;

  final HostOs? _os;
  final String _home;
  final DateTime Function() _clock;
  Timer? _timer;
  bool _disposed = false;
  final _pending = <Future<void>>[];

  /// Exit code a `check_script` can return to skip waking the LLM at 0 tokens.
  static const checkSkipExitCode = 10;

  static const _checkMaxStdout = 12000;
  static const _checkMaxStderr = 4000;
  static const _minScrubMargin = 512;

  /// A run found later than this after its time (the app was closed or the Mac asleep) is missed:
  /// the brain decides whether it still makes sense, instead of it just running.
  static const missedAfter = Duration(minutes: 2);

  /// Runs kept per routine in the history.
  static const historyLimit = 100;

  static const _scheduleSchema = {
    'description': 'once {at:"2026-11-24T08:30"}, daily {time:"08:30",days?:[1,5]} (1=Mon), interval {minutes:60}.',
    ..._scheduleFields,
  };

  static const _scheduleFields = {
    'type': 'object',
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
    'description': 'Project folder: runs a worker there (may call routine_no_update); update "" removes.',
  };

  /// Tool definitions parameterized for [os].
  static List<McpTool> toolsFor([HostOs? os]) {
    final shell = HostPlatform.shellLabel(os);
    final checkScriptProperty = {
      'type': 'string',
      'description': 'Local $shell run before LLM; skips on {"wakeAgent":false}, empty stdout or exit 10, else passes stdout. '
          'update "" removes.',
    };
    return [
      McpTool(
        'routine',
        'Reminders and routines. create: fires as "[routine" (or "[routine missed" if late). project runs a worker '
            'there; check_script runs local $shell before waking LLM (0 tokens when skipped). update: id + changed fields '
            '(enabled false pauses). delete: id. log: record run status (required for missed).',
        {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['create', 'update', 'delete', 'log'],
            },
            'id': {'type': 'integer'},
            'name': {'type': 'string', 'description': 'Short title in user language.'},
            'prompt': {'type': 'string'},
            'schedule': _scheduleSchema,
            'project': _projectProperty,
            'check_script': checkScriptProperty,
            'enabled': {'type': 'boolean'},
            'run': {'type': 'integer'},
            'status': {
              'type': 'string',
              'enum': ['ran', 'skipped', 'no_update'],
            },
            'result': {'type': 'string', 'description': 'log: short note.'},
          },
          'required': ['action'],
        },
        annotations: const McpToolAnnotations(
          readOnlyHint: false,
          destructiveHint: true,
          idempotentHint: false,
          openWorldHint: false,
        ),
      ),
      const McpTool(
        'list_routines',
        'Routines and reminders: schedule, next and last run, missed runs still pending. With id: '
            'its run history.',
        {
          'type': 'object',
          'properties': {
            'id': {'type': 'integer'},
          },
        },
        annotations: McpToolAnnotations(
          readOnlyHint: true,
          destructiveHint: false,
          idempotentHint: true,
          openWorldHint: false,
        ),
      ),
    ];
  }

  @override
  final List<McpTool> tools;

  void start() {
    tick();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => tick());
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }

  void _track(Future<void> future) {
    _pending.add(future);
    future.whenComplete(() => _pending.remove(future));
  }

  /// Completes once all pending async check scripts and worker launches started so far settle.
  @visibleForTesting
  Future<void> get settled async {
    while (_pending.isNotEmpty) {
      await Future.wait(List.of(_pending));
    }
  }

  /// The level of a routine run's turn, from its "[routine" message: the level of who asked for
  /// it, when it was below 3 ([levelKey] in the tool's arguments, set by the assistant); else 3.
  static int levelOf(String message) {
    final m = _levelMark.firstMatch(message.split('\n').first);
    return m == null ? 3 : int.parse(m.group(1)!);
  }

  static final _levelMark = RegExp(r'^\[routine\b.*; level ([0-2]): ');

  /// The argument the assistant adds to the routine tool: the level of the turn's speaker. Not in
  /// the schema: the brain does not set it.
  static const levelKey = '_speaker_level';

  /// The tools that get [levelKey].
  static const levelTools = {'routine'};

  static String _levelNote(int? level) =>
      level == null || level >= 3 ? '' : '; level $level: asked for by a level $level speaker, so this run is level $level too';

  @override
  Future<ToolResult> call(String name, Map<String, dynamic> args) async {
    final id = (args['id'] as num?)?.toInt();
    final caller = (args[levelKey] as num?)?.toInt() ?? 3;
    if (name == 'list_routines') return id == null ? ToolResult(_list()) : _history(id);
    if (name != 'routine') return ToolResult.error('error: unknown tool $name');
    final action = args['action'];
    if (id != null && caller < 3 && (action == 'update' || action == 'delete')) {
      final r = store.db.select('SELECT level FROM routines WHERE id = ?', [id]).firstOrNull;
      if (r != null && ((r['level'] as int?) ?? 3) > caller) {
        return ToolResult.error('error: routine $id is not theirs to change (a level $caller speaker asked)');
      }
    }
    switch (action) {
      case 'create':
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
        final (checkScript, badCheck) = _checkScript(args['check_script'], caller);
        if (badCheck != null) return ToolResult.error('error: $badCheck');
        final next = nextRun(schedule as Map<String, dynamic>, _clock());
        if (next == null) return const ToolResult.error('error: that time is already past');
        store.db.execute(
          'INSERT INTO routines(name, prompt, schedule, next_run, created, project, level, check_script) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            routineName,
            prompt,
            jsonEncode(schedule),
            next.millisecondsSinceEpoch,
            Store.now(),
            project,
            caller < 3 ? caller : null,
            checkScript,
          ],
        );
        return ToolResult('created routine ${store.db.lastInsertRowId}; next run ${formatStamp(next)}'
            '${project == null ? '' : ', as a worker in project $project'}'
            '${checkScript == null ? '' : ', with check_script'}');
      case 'log':
        return await _log(args);
      case 'update':
        if (id == null) return const ToolResult.error('error: id is required');
        return _update(id, args);
      case 'delete':
        if (id == null) return const ToolResult.error('error: id is required');
        store.db.execute('DELETE FROM routines WHERE id = ?', [id]);
        return store.db.updatedRows > 0
            ? ToolResult('deleted routine $id')
            : ToolResult.error('error: no routine $id');
    }
    return const ToolResult.error('error: action must be create, update, delete or log');
  }

  ToolResult _update(int id, Map<String, dynamic> args) {
    final rows = store.db.select('SELECT * FROM routines WHERE id = ?', [id]);
    if (rows.isEmpty) return ToolResult.error('error: no routine $id');
    final r = rows.first;
    final caller = (args[levelKey] as num?)?.toInt() ?? 3;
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
      if (p != null && caller < 3) {
        return const ToolResult.error('error: a routine with a project starts a worker: only the owner can ask for one');
      }
      project = p;
    }
    var checkScript = r['check_script'] as String?;
    if (args.containsKey('check_script') && args['check_script'] != null) {
      final (cs, bad) = _checkScript(args['check_script'], caller);
      if (bad != null) return ToolResult.error('error: $bad');
      checkScript = cs;
    }
    final enabled = (args['enabled'] as bool?) ?? r['enabled'] == 1;
    final next = enabled ? nextRun(schedule, _clock()) : null;
    if (enabled && next == null) return const ToolResult.error('error: that time is already past');
    store.db.execute(
      'UPDATE routines SET name = ?, prompt = ?, schedule = ?, enabled = ?, next_run = ?, project = ?, '
      'check_script = ? WHERE id = ?',
      [
        (args['name'] as String?)?.trim() ?? r['name'],
        (args['prompt'] as String?)?.trim() ?? r['prompt'],
        jsonEncode(schedule),
        enabled ? 1 : 0,
        next?.millisecondsSinceEpoch,
        project,
        checkScript,
        id,
      ],
    );
    return ToolResult('updated routine $id${next == null ? ' (paused)' : '; next run ${formatStamp(next)}'}'
        '${project == null ? '' : ', as a worker in project $project'}'
        '${checkScript == null ? '' : ', with check_script'}');
  }

  /// Validates a routine's `check_script`: trimmed command, null when empty, or an error message.
  (String?, String?) _checkScript(Object? raw, int caller) {
    final s = '${raw ?? ''}'.trim();
    if (s.isEmpty) return (null, null);
    if (caller < 3) {
      return (null, 'a routine with a check_script runs local commands: only the owner can ask for one');
    }
    final refused = CommandTools.guardCommand(s, protect);
    if (refused != null) return (null, refused.replaceFirst(RegExp(r'^error:\s*'), ''));
    return (s, null);
  }

  /// Validates a routine's project: the folder name of a project (its own spelling), null when
  /// [raw] is empty, or an error message.
  (String?, String?) _project(Object? raw) {
    final name = '${raw ?? ''}'.trim();
    if (name.isEmpty) return (null, null);
    final p = projects;
    if (p == null || startWorker == null) return (null, 'routines can\'t run in a project here');
    final path = HostPlatform.hasPathSeparator(name) || name.startsWith('.') || name.startsWith('~') ? null : p.resolve(name);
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

  /// Evaluates a completed `check_script` run into whether to wake the LLM, why, and context.
  static ({bool wake, String reason, String context, bool failed}) evaluateCheckScript({
    required int? exitCode,
    required String stdout,
    required String stderr,
    bool timedOut = false,
  }) {
    final out = stdout.trim();
    final err = stderr.trim();
    if (timedOut) {
      final body = [if (out.isNotEmpty) out, if (err.isNotEmpty) 'stderr:\n$err'].join('\n');
      return (
        wake: true,
        reason: 'timed out',
        context: body.isEmpty ? 'check_script timed out' : 'check_script timed out\n$body',
        failed: true,
      );
    }

    final parsed = _parseCheckJson(out);
    if (parsed != null) {
      final wake = parsed['wakeAgent'];
      if (wake is bool) {
        if (!wake) {
          final note = _firstString(parsed, const ['reason', 'note', 'message']);
          return (wake: false, reason: note ?? 'wakeAgent false', context: '', failed: false);
        }
        final hasOnlyKnownKeys = parsed.keys.every((k) => k == 'wakeAgent' || k == 'context' || k == 'reason');
        final rawCtx = parsed['context'];
        final ctx = rawCtx is String && hasOnlyKnownKeys ? rawCtx : out;
        return (
          wake: true,
          reason: _firstString(parsed, const ['reason']) ?? 'wakeAgent true',
          context: ctx.trim(),
          failed: false,
        );
      }
    }

    if (exitCode == checkSkipExitCode) {
      return (
        wake: false,
        reason: out.isEmpty ? 'exit $checkSkipExitCode' : 'exit $checkSkipExitCode: ${_clip(out, 300)}',
        context: '',
        failed: false,
      );
    }

    if (exitCode == 0 && out.isEmpty) {
      return (wake: false, reason: 'empty output', context: '', failed: false);
    }

    if (exitCode == 0) {
      return (wake: true, reason: 'output', context: out, failed: false);
    }

    final combined = [
      if (out.isNotEmpty) out,
      if (err.isNotEmpty) 'stderr:\n$err',
    ].join('\n');
    return (wake: true, reason: 'exit $exitCode', context: combined, failed: true);
  }

  static Map<String, dynamic>? _parseCheckJson(String out) {
    if (out.isEmpty) return null;
    try {
      final decoded = jsonDecode(out);
      if (decoded is Map<String, dynamic> && decoded['wakeAgent'] is bool) return decoded;
    } catch (_) {}
    final lines = out.split(RegExp(r'\r?\n')).map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    if (lines.length > 1) {
      try {
        final decoded = jsonDecode(lines.last);
        if (decoded is Map<String, dynamic> && decoded['wakeAgent'] is bool) return decoded;
      } catch (_) {}
    }
    return null;
  }

  static String? _firstString(Map<String, dynamic> map, List<String> keys) {
    for (final k in keys) {
      final v = map[k];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    return null;
  }

  Future<({bool wake, String reason, String context, bool failed})> _runCheckScript(
    String script, {
    required String cwd,
    int? runId,
  }) async {
    final refused = CommandTools.guardCommand(script, protect);
    if (refused != null) return (wake: true, reason: 'refused', context: refused, failed: true);
    if (!Directory(cwd).existsSync()) {
      return (wake: true, reason: 'cwd missing', context: 'working directory not found: $cwd', failed: true);
    }
    var cmd = script;
    var env = const <String, String>{};
    if (vault != null) {
      try {
        (cmd, env) = vault!.commandWithEnv(script, powershell: Platform.isWindows);
      } on VaultException catch (e) {
        return (wake: true, reason: 'vault error', context: '$e', failed: true);
      }
    }
    final sh = HostPlatform.commandShell(cmd);
    final Process p;
    try {
      p = await HostPlatform.startIsolated(sh.executable, sh.args, workingDirectory: cwd, environment: env);
    } catch (e) {
      return (wake: true, reason: 'launch failed', context: '$e', failed: true);
    }
    if (runId != null && locks != null) {
      unawaited(locks!.attachChildPid(type: JobLocks.typeRoutineRun, id: '$runId', childPid: p.pid));
    }
    unawaited(p.stdin.close());
    final margin = vault == null ? 0 : max(vault!.maxScrubLength, _minScrubMargin);
    final outBuf =
        CommandOutputBuffer(headLimit: _checkMaxStdout * 2 ~/ 3, tailLimit: _checkMaxStdout ~/ 3, margin: margin);
    final errBuf =
        CommandOutputBuffer(headLimit: _checkMaxStderr * 2 ~/ 3, tailLimit: _checkMaxStderr ~/ 3, margin: margin);
    final outDone = Completer<void>();
    final errDone = Completer<void>();
    void finish(Completer<void> c) {
      if (!c.isCompleted) c.complete();
    }

    final outSub = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).listen(
          outBuf.add,
          onError: (_) => finish(outDone),
          onDone: () => finish(outDone),
        );
    final errSub = p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(
          errBuf.add,
          onError: (_) => finish(errDone),
          onDone: () => finish(errDone),
        );
    try {
      final code = await p.exitCode.timeout(checkTimeout);
      await Future.wait([outDone.future, errDone.future])
          .timeout(const Duration(seconds: 2), onTimeout: () => const []);
      return evaluateCheckScript(
        exitCode: code,
        stdout: outBuf.finish(vault),
        stderr: errBuf.finish(vault),
      );
    } on TimeoutException {
      await CommandTools.killTree(p);
      await outSub.cancel();
      await errSub.cancel();
      return evaluateCheckScript(
        exitCode: null,
        stdout: outBuf.finish(vault),
        stderr: errBuf.finish(vault),
        timedOut: true,
      );
    } finally {
      await outSub.cancel();
      await errSub.cancel();
      if (runId != null && locks != null && !_disposed) {
        locks!.attachChild(type: JobLocks.typeRoutineRun, id: '$runId', childPid: null, childStart: null);
      }
    }
  }

  static String _augmentPrompt(String prompt, ({bool wake, String reason, String context, bool failed}) res) {
    final header = res.failed ? 'check_script failed (${res.reason}):' : 'check_script output:';
    if (res.context.isEmpty) return '$prompt\n\n$header';
    return '$prompt\n\n$header\n${Untrusted.quote('check_script', res.context)}';
  }

  Map<String, Object?> _routineMeta(Row r, String due, String phase) => {
        'routine_id': r['id'] as int,
        'name': r['name'] as String,
        'due': due,
        if (r['project'] != null) 'project': r['project'] as String,
        'phase': phase,
      };

  Future<void> _fireWithCheck(
    Row r,
    int run,
    String script, {
    required String? project,
    required String? cwd,
    required String due,
  }) async {
    final res = await _runCheckScript(script, cwd: cwd ?? _home, runId: run);
    if (_disposed) return;
    if (!res.wake) {
      store.db.execute(
        "UPDATE routine_runs SET status = 'skipped', at = ?, result = ? WHERE id = ?",
        [_clock().millisecondsSinceEpoch, 'check_script: ${_clip(res.reason, 300)}', run],
      );
      locks?.release(type: JobLocks.typeRoutineRun, id: '$run');
      return;
    }
    final prompt = _augmentPrompt(r['prompt'] as String, res);
    if (cwd != null) {
      locks?.updateMeta(
        type: JobLocks.typeRoutineRun,
        id: '$run',
        meta: _routineMeta(r, due, 'starting_worker'),
        clearChild: true,
      );
      await _work(r, run, cwd, due: due, task: prompt);
    } else {
      if (holdBrainTurnLock) {
        locks?.updateMeta(
          type: JobLocks.typeRoutineRun,
          id: '$run',
          meta: _routineMeta(r, due, 'brain'),
          clearChild: true,
        );
      } else {
        locks?.release(type: JobLocks.typeRoutineRun, id: '$run');
      }
      notify('[routine ${r['id']} «${r['name']}», due $due, run $run'
          '${project == null ? '' : '; its project $project is gone, so it comes to you'}'
          '${_levelNote(r['level'] as int?)}]\n$prompt');
    }
  }

  void _recordNoUpdate(int run, int wid, String reason) {
    if (_disposed) return;
    final clean = reason.trim();
    final note = clean.isEmpty ? 'worker $wid' : 'worker $wid: ${_clip(clean, 300)}';
    store.db.execute(
      "UPDATE routine_runs SET status = 'no_update', at = ?, result = ? WHERE id = ?",
      [_clock().millisecondsSinceEpoch, note, run],
    );
  }

  /// Starts the worker of routine [r] (with a project, in [cwd]) for [run], and notes it on the
  /// run. If it can't start, the routine's prompt goes to the brain instead. Returns the note.
  Future<String> _work(Row r, int run, String cwd, {required String due, String? task}) async {
    final prompt = task ?? r['prompt'] as String;
    String note;
    try {
      final wid = await startWorker!(
        r['name'] as String,
        prompt,
        cwd: cwd,
        origin: 'routine ${r['id']} «${r['name']}», run $run',
        onNoUpdate: (workerId, reason) => _recordNoUpdate(run, workerId, reason),
      );
      note = 'started worker $wid in project ${r['project']}';
      locks?.release(type: JobLocks.typeRoutineRun, id: '$run');
    } catch (e) {
      note = 'its worker in project ${r['project']} did not start: $e';
      if (holdBrainTurnLock) {
        locks?.updateMeta(
          type: JobLocks.typeRoutineRun,
          id: '$run',
          meta: _routineMeta(r, due, 'brain'),
          clearChild: true,
        );
      } else {
        locks?.release(type: JobLocks.typeRoutineRun, id: '$run');
      }
      notify('[routine ${r['id']} «${r['name']}», due $due, run $run; $note, so it comes to you'
          '${_levelNote(r['level'] as int?)}]\n$prompt');
    }
    if (!_disposed) {
      store.db.execute('UPDATE routine_runs SET result = ? WHERE id = ?', [note, run]);
    }
    return note;
  }

  String _list() {
    final rows = store.db.select('SELECT * FROM routines ORDER BY enabled DESC, next_run');
    if (rows.isEmpty) return 'no routines';
    final waiting = store.db.select("SELECT * FROM routine_runs WHERE status = 'missed' ORDER BY id");
    return [
      if (waiting.isNotEmpty)
        'missed runs waiting to be run or skipped (routine log): '
            '${waiting.map((w) => 'run ${w['id']} of routine ${w['routine_id']}').join(', ')}',
      ...rows.map((r) {
        final next = r['next_run'] as int?;
        final check = (r['check_script'] as String?)?.trim();
        final last = store.db.select(
            'SELECT * FROM routine_runs WHERE routine_id = ? ORDER BY id DESC LIMIT 1', [r['id']]);
        return '${r['id']} «${r['name']}» ${describe(jsonDecode(r['schedule'] as String) as Map<String, dynamic>)}'
            '${r['project'] == null ? '' : ', as a worker in project ${r['project']}'}'
            '${r['enabled'] == 1 && next != null ? ', next ${formatStamp(DateTime.fromMillisecondsSinceEpoch(next))}' : ', paused'}'
            '${last.isEmpty ? '' : '\n  last: ${describeRun(last.first)}'}'
            '${check == null || check.isEmpty ? '' : '\n  check_script: ${_clip(check, 200)}'}'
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
    if (run == null || (status != 'ran' && status != 'skipped' && status != 'no_update')) {
      return const ToolResult.error('error: run and status (ran, skipped or no_update) are required');
    }
    final was = store.db.select(
        'SELECT u.status, u.due, r.* FROM routine_runs u JOIN routines r ON r.id = u.routine_id WHERE u.id = ?',
        [run]).firstOrNull;
    final caller = (args[levelKey] as num?)?.toInt() ?? 3;
    if (was != null && caller < 3 && ((was['level'] as int?) ?? 3) > caller) {
      return ToolResult.error('error: run $run is not theirs to log (a level $caller speaker asked)');
    }
    final result = (args['result'] as String?)?.trim();
    store.db.execute(
      'UPDATE routine_runs SET status = ?, at = ?, result = coalesce(?, result) WHERE id = ?',
      [status, _clock().millisecondsSinceEpoch, result == null || result.isEmpty ? null : result, run],
    );
    if (store.db.updatedRows == 0) return ToolResult.error('error: no run $run');
    // A missed run of a routine with a project is run by its worker, started now (respecting check_script).
    if (status == 'ran' && was != null && was['status'] == 'missed' && was['project'] != null) {
      final cwd = _projectDir(was['project'] as String);
      if (cwd == null) {
        return ToolResult('logged run $run as ran, but its project ${was['project']} is gone: do what its '
            'prompt says yourself');
      }
      final due = formatStamp(DateTime.fromMillisecondsSinceEpoch(was['due'] as int));
      var task = was['prompt'] as String;
      final checkScript = (was['check_script'] as String?)?.trim();
      if (checkScript != null && checkScript.isNotEmpty) {
        locks?.acquire(
          type: JobLocks.typeRoutineRun,
          id: '$run',
          meta: _routineMeta(was, due, 'check_script'),
          startedAt: _clock().millisecondsSinceEpoch,
        );
        final res = await _runCheckScript(checkScript, cwd: cwd, runId: run);
        if (!res.wake) {
          final note = 'check_script: ${_clip(res.reason, 300)}';
          store.db.execute(
            "UPDATE routine_runs SET status = 'skipped', at = ?, result = ? WHERE id = ?",
            [_clock().millisecondsSinceEpoch, note, run],
          );
          locks?.release(type: JobLocks.typeRoutineRun, id: '$run');
          return ToolResult('logged run $run as skipped ($note)');
        }
        task = _augmentPrompt(task, res);
      }
      locks?.acquire(
        type: JobLocks.typeRoutineRun,
        id: '$run',
        meta: _routineMeta(was, due, 'starting_worker'),
        startedAt: _clock().millisecondsSinceEpoch,
      );
      return ToolResult('logged run $run as ran; ${await _work(was, run, cwd, due: due, task: task)}');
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
          'no_update' => 'no update $at',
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
      final checkScript = (r['check_script'] as String?)?.trim();
      if (late) {
        final where = project == null
            ? ''
            : cwd == null
                ? '\n  its project $project is gone: if you run it, do it yourself'
                : '\n  runs as a worker in project $project: routine log with status ran starts it';
        missed.add('- run $run: routine $id «${r['name']}», ${describe(schedule)}, '
            '${count > 1 ? 'missed $count runs, the latest due' : 'due'} ${formatStamp(dueAt)} '
            '(${_span(now.difference(dueAt))} ago)$where${_levelNote(r['level'] as int?)}\n  prompt: ${r['prompt']}');
        final level = r['level'] as int?;
        if (level != null && level < missedLevel) missedLevel = level;
      } else if (checkScript != null && checkScript.isNotEmpty) {
        final dueStamp = formatStamp(dueAt);
        locks?.acquire(
          type: JobLocks.typeRoutineRun,
          id: '$run',
          meta: _routineMeta(r, dueStamp, 'check_script'),
          startedAt: now.millisecondsSinceEpoch,
        );
        _track(_fireWithCheck(r, run, checkScript, project: project, cwd: cwd, due: dueStamp));
      } else if (cwd != null) {
        final dueStamp = formatStamp(dueAt);
        locks?.acquire(
          type: JobLocks.typeRoutineRun,
          id: '$run',
          meta: _routineMeta(r, dueStamp, 'starting_worker'),
          startedAt: now.millisecondsSinceEpoch,
        );
        _track(_work(r, run, cwd, due: dueStamp));
      } else {
        final dueStamp = formatStamp(dueAt);
        if (holdBrainTurnLock) {
          locks?.acquire(
            type: JobLocks.typeRoutineRun,
            id: '$run',
            meta: _routineMeta(r, dueStamp, 'brain'),
            startedAt: now.millisecondsSinceEpoch,
          );
        }
        notify('[routine $id «${r['name']}», due $dueStamp, run $run'
            '${project == null ? '' : '; its project $project is gone, so it comes to you'}'
            '${_levelNote(r['level'] as int?)}]\n${r['prompt']}');
      }
    }
    if (missed.isEmpty) return;
    notify('[routine missed: Minerva was closed or the ${HostPlatform.deviceLabel(_os)} was asleep when ${missed.length == 1 ? 'this was' : 'these were'} '
        'due; it is now ${formatStamp(now)}${_levelNote(missedLevel)}]\n'
        'For each one, decide whether it still makes sense now, given its prompt, its time and how late it is '
        '(a morning reminder still does at 10:00, not at 18:00; something tied to a moment that has passed does not). '
        'If it does, do what its prompt says now; if not, skip it. Then call routine with action log, its run and '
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

  static String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}… [cut, ${s.length} chars]';
}
