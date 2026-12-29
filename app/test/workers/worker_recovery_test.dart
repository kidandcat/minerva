import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/models.dart';
import 'package:minerva/projects/projects.dart';
import 'package:minerva/store/job_locks.dart';
import 'package:minerva/store/store.dart';
import 'package:minerva/workers/startup_recovery.dart';
import 'package:minerva/workers/workers.dart';
import 'package:sqlite3/sqlite3.dart' as sq;

class _FakeSession implements BrainSession {
  _FakeSession({
    required this.provider,
    required this.model,
    required this.workDir,
    required this.sessionId,
    required this.systemPrompt,
    this.failStart,
  });

  final BrainProvider provider;
  final String model;
  final String workDir;
  final String? sessionId;
  final String systemPrompt;
  final Object? failStart;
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
  Future<void> start() async {
    if (failStart != null) throw failStart!;
  }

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

bool _pidAlive(int targetPid) {
  if (Platform.isWindows) {
    return Process.runSync('tasklist', ['/FI', 'PID eq $targetPid', '/NH']).stdout.toString().contains('$targetPid');
  }
  final psBin = File('/bin/ps').existsSync() ? '/bin/ps' : 'ps';
  final r = Process.runSync(psBin, ['-p', '$targetPid', '-o', 'stat=']);
  if (r.exitCode != 0) return false;
  final st = '${r.stdout}'.trim();
  return st.isNotEmpty && !st.startsWith('Z');
}

Future<bool> _waitDead(int targetPid, {Duration timeout = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (!_pidAlive(targetPid)) return true;
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
  return !_pidAlive(targetPid);
}

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('minerva-recovery-test');
  });

  tearDown(() async {
    for (var i = 0; i < 10; i++) {
      try {
        if (tmp.existsSync()) tmp.deleteSync(recursive: true);
        break;
      } on FileSystemException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  Workers makeWorkers(
    Store store, {
    required List<String> notices,
    required List<_FakeSession> sessions,
    JobLocks? locks,
    DateTime Function()? clock,
    Set<int> failWorkerIds = const {},
    bool Function(BrainProvider, String)? hasSavedSession,
  }) {
    final w = Workers(
      store: store,
      hostTools: const [],
      projects: Projects('${tmp.path}/projects', home: tmp.path),
      notify: notices.add,
      locks: locks,
      clock: clock,
    );
    if (hasSavedSession != null) w.hasSavedSession = hasSavedSession;
    w.newSession = ({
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
      if (failWorkerIds.isNotEmpty && sessionId != null && failWorkerIds.contains(int.tryParse(sessionId.replaceFirst('fail-', '')))) {
        return _FakeSession(
          provider: provider,
          model: model,
          workDir: workDir,
          sessionId: sessionId,
          systemPrompt: systemPrompt,
          failStart: StateError('simulated start failure'),
        );
      }
      final s = _FakeSession(
        provider: provider,
        model: model,
        workDir: workDir,
        sessionId: sessionId,
        systemPrompt: systemPrompt,
      );
      sessions.add(s);
      return s;
    };
    return w;
  }

  /// Spawns a disposable sleeper process in its own session so killing it never touches tests.
  Future<int> spawnSleeper() async {
    final p = await HostPlatform.startIsolated('/bin/sh', ['-c', 'sleep 60']);
    addTearDown(() async {
      if (_pidAlive(p.pid)) {
        await HostPlatform.killPidTree(p.pid);
      }
    });
    return p.pid;
  }

  test('SIGKILL owner crash recovers and resumes normal worker preserving session, cwd, choice and no_computer',
      () async {
    final dbDir = '${tmp.path}/sigkill';
    final projectDir = Directory('${tmp.path}/projects/Demo')..createSync(recursive: true);
    File('${projectDir.path}/README.md').writeAsStringSync('Demo.\n');

    // Create DB and worker via a disposable subprocess, then SIGKILL that owner process.
    final holder = await HostPlatform.startIsolated(
      (HostPlatform.findExecutable('dart', HostPlatform.pathValue(Platform.environment)) ?? 'dart'),
      [
        '--packages=${Directory.current.path}/.dart_tool/package_config.json',
        (File('${tmp.path}/holder.dart')
              ..writeAsStringSync('''
import 'dart:convert';
import 'dart:io';
import 'package:minerva/app/host_platform.dart';
import 'package:minerva/store/job_locks.dart';
import 'package:minerva/store/store.dart';

void main(List<String> args) async {
  final store = await Store.open(args[0]);
  final locks = JobLocks(store);
  final started = Store.now();
  store.db.execute(
    'INSERT INTO workers(title, task, status, session_id, started, cwd, choice, kind) '
    "VALUES ('Crash job', 'Finish task', 'running', 'claude-saved-1', ?, ?, ?, 'no_computer')",
    [started, args[1], jsonEncode({'provider': 'claude', 'model': 'opus', 'effort': 'high'})],
  );
  final wid = store.db.lastInsertRowId;
  locks.acquire(
    type: JobLocks.typeWorker,
    id: '\$wid',
    meta: {'title': 'Crash job', 'kind': 'no_computer'},
    startedAt: started,
  );
  stdout.writeln('LOCKED wid=\$wid pid=\$pid start=\${HostPlatform.currentProcessStart}');
  await stdout.flush();
  await Future<void>.delayed(const Duration(seconds: 60));
}
'''))
            .path,
        dbDir,
        projectDir.path,
      ],
    );
    final line = await holder.stdout.transform(utf8.decoder).transform(const LineSplitter()).first;
    expect(line, startsWith('LOCKED '));
    Process.killPid(holder.pid, ProcessSignal.sigkill);
    expect(await _waitDead(holder.pid), isTrue);

    final store = await Store.open(dbDir);
    addTearDown(store.close);
    final notices = <String>[];
    final sessions = <_FakeSession>[];
    final w = makeWorkers(store, notices: notices, sessions: sessions);
    addTearDown(w.dispose);

    final report = await w.recoverInterrupted();
    expect(report.resumed.map((e) => e.id), [1]);
    expect(report.notResumed, isEmpty);
    expect(sessions, hasLength(1));
    expect(sessions.single.sessionId, 'claude-saved-1');
    expect(sessions.single.workDir, projectDir.path);
    expect(sessions.single.model, contains('opus'));
    expect(sessions.single.sent.single, Workers.restartResumePrompt);
    expect(sessions.single.systemPrompt, contains('no screen and no mouse or keyboard'));
    expect(store.db.select('SELECT status FROM workers WHERE id = 1').single['status'], 'running');
    expect(store.db.select('SELECT * FROM job_locks WHERE job_type = \'worker\' AND job_id = \'1\''), hasLength(1));
    expect(notices, hasLength(1));
    expect(notices.single, startsWith('[workers recovery]'));
    expect(notices.single, contains('Crash job'));
  }, skip: Platform.isWindows ? 'POSIX only' : false, timeout: const Timeout(Duration(seconds: 45)));

  test('normal shutdown statuses (done, failed, stopped) and pre-existing interrupted are never resumed', () async {
    final store = await Store.open('${tmp.path}/normal');
    addTearDown(store.close);
    final notices = <String>[];
    final sessions = <_FakeSession>[];
    final w1 = makeWorkers(store, notices: notices, sessions: sessions);

    await w1.call('start_worker', {'title': 'Done W', 'task': 't1'});
    sessions.last.finish('ok');
    await pumpEventQueue();

    await w1.call('start_worker', {'title': 'Fail W', 'task': 't2'});
    sessions.last.finish('', error: 'boom');
    await pumpEventQueue();

    await w1.call('start_worker', {'title': 'Stop W', 'task': 't3'});
    expect(w1.stop(3), isTrue);

    // Pre-existing interrupted worker with no lock (from before upgrade).
    store.db.execute(
      "INSERT INTO workers(title, task, status, session_id, started) VALUES ('Old interrupted', 't4', 'interrupted', 'old-sid', ?)",
      [Store.now()],
    );
    expect(store.db.select('SELECT * FROM job_locks'), isEmpty);
    w1.dispose();
    notices.clear();

    final w2 = makeWorkers(store, notices: notices, sessions: sessions);
    addTearDown(w2.dispose);
    final report = await w2.recoverInterrupted();
    expect(report.hasItems, isFalse);
    expect(sessions, hasLength(3)); // no new sessions started
    expect(notices, isEmpty);
  });

  test('live owner jobs are untouched while PID-reused owner is recovered safely without killing innocent child PID',
      () async {
    final store = await Store.open('${tmp.path}/pid-reuse');
    addTearDown(store.close);

    final liveOwnerPid = await spawnSleeper();
    final liveOwnerStart = HostPlatform.processStartTimeSync(liveOwnerPid)!;
    final innocentPid = await spawnSleeper();

    // Worker 1: genuinely owned by liveOwnerPid + matching start time -> MUST stay untouched.
    final now = Store.now();
    store.db.execute(
      "INSERT INTO workers(title, task, status, session_id, started) VALUES ('Live Owner', 't1', 'running', 'sid-live', ?)",
      [now],
    );
    store.db.execute(
      'INSERT INTO job_locks(job_type, job_id, instance_id, owner_pid, owner_start, started_at) '
      "VALUES ('worker', '1', 'inst-live', ?, ?, ?)",
      [liveOwnerPid, liveOwnerStart, now],
    );

    // Worker 2: owner PID matches liveOwnerPid, BUT owner_start differs (PID reused!) and child_start differs from innocentPid.
    store.db.execute(
      "INSERT INTO workers(title, task, status, session_id, started) VALUES ('Reused PID', 't2', 'running', 'sid-reused', ?)",
      [now],
    );
    store.db.execute(
      'INSERT INTO job_locks(job_type, job_id, instance_id, owner_pid, owner_start, child_pid, child_start, started_at) '
      "VALUES ('worker', '2', 'inst-old', ?, 'Tue Dec 29 01:00:00 2020', ?, 'Tue Dec 29 01:00:00 2020', ?)",
      [liveOwnerPid, innocentPid, now],
    );

    final notices = <String>[];
    final sessions = <_FakeSession>[];
    final w = makeWorkers(store, notices: notices, sessions: sessions);
    addTearDown(w.dispose);
    final report = await w.recoverInterrupted();

    // Live owner untouched:
    expect(store.db.select('SELECT status FROM workers WHERE id = 1').single['status'], 'running');
    expect(
      store.db.select("SELECT instance_id FROM job_locks WHERE job_type = 'worker' AND job_id = '1'").single['instance_id'],
      'inst-live',
    );
    // PID-reused owner recovered:
    expect(report.resumed.map((e) => e.id), [2]);
    expect(sessions.single.sessionId, 'sid-reused');
    // Innocent process whose PID collided with stale child_pid was NOT killed:
    expect(_pidAlive(innocentPid), isTrue);
  }, skip: Platform.isWindows ? 'POSIX only' : false);

  test('dead owner with live orphan child kills orphan (verified PID + start time) before resuming', () async {
    final store = await Store.open('${tmp.path}/orphan');
    addTearDown(store.close);
    final orphanPid = await spawnSleeper();
    final orphanStart = HostPlatform.processStartTimeSync(orphanPid)!;
    expect(_pidAlive(orphanPid), isTrue);

    final now = Store.now();
    store.db.execute(
      "INSERT INTO workers(title, task, status, session_id, started) VALUES ('Orphan Worker', 't', 'running', 'sid-orphan', ?)",
      [now],
    );
    final oldLocks = JobLocks(store);
    oldLocks.acquire(
      type: JobLocks.typeWorker,
      id: '1',
      childPid: orphanPid,
      childStart: orphanStart,
      startedAt: now,
    );
    oldLocks.dispose(); // simulates dead owner without releasing SQLite lock

    final notices = <String>[];
    final sessions = <_FakeSession>[];
    final w = makeWorkers(store, notices: notices, sessions: sessions);
    addTearDown(w.dispose);

    final report = await w.recoverInterrupted();
    expect(_pidAlive(orphanPid), isFalse, reason: 'orphan child should be dead before resuming');
    expect(report.resumed.map((e) => e.id), [1]);
    expect(sessions, hasLength(1));
  }, skip: Platform.isWindows ? 'POSIX only' : false);

  test('double startup (sequential and concurrent subprocesses) claims and resumes atomically once', () async {
    final dbDir = '${tmp.path}/double';
    final store = await Store.open(dbDir);
    final now = Store.now();
    store.db.execute(
      "INSERT INTO workers(title, task, status, session_id, started) VALUES ('Race Job', 't', 'running', 'sid-race', ?)",
      [now],
    );
    final deadLocks = JobLocks(
      store,
      instanceId: 'dead-owner-race',
      ownerPid: 999999,
      ownerStart: 'Tue Dec 29 01:00:00 2020',
    );
    deadLocks.acquire(type: JobLocks.typeWorker, id: '1', startedAt: now);
    deadLocks.dispose();
    store.close();

    // Concurrent race between two separate Dart OS processes hitting the same SQLite DB.
    final probe = File('${tmp.path}/claim_probe.dart')..writeAsStringSync('''
import 'dart:io';
import 'package:minerva/store/job_locks.dart';
import 'package:minerva/store/store.dart';

void main(List<String> args) async {
  final store = await Store.open(args[0]);
  final locks = JobLocks(store);
  final claimed = locks.claimStale();
  stdout.writeln('CLAIMED=\${claimed.map((l) => l.id).join(",")}');
  locks.dispose();
  store.close();
}
''');
    final results = await Future.wait([
      Process.run((HostPlatform.findExecutable('dart', HostPlatform.pathValue(Platform.environment)) ?? 'dart'), [
        '--packages=${Directory.current.path}/.dart_tool/package_config.json',
        probe.path,
        dbDir,
      ]),
      Process.run((HostPlatform.findExecutable('dart', HostPlatform.pathValue(Platform.environment)) ?? 'dart'), [
        '--packages=${Directory.current.path}/.dart_tool/package_config.json',
        probe.path,
        dbDir,
      ]),
    ]);
    for (final r in results) {
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }
    final claims = [for (final r in results) '${r.stdout}'.trim()];
    expect(claims.where((c) => c == 'CLAIMED=1'), hasLength(1), reason: 'got $claims');
    expect(claims.where((c) => c == 'CLAIMED='), hasLength(1), reason: 'got $claims');

    // Sequential double startup of Workers also recovers at most once.
    final s2 = await Store.open(dbDir);
    addTearDown(s2.close);
    s2.db.execute("UPDATE workers SET status = 'running' WHERE id = 1");
    final dl2 = JobLocks(s2, instanceId: 'dead-owner-seq', ownerPid: 999999, ownerStart: 'Tue Dec 29 01:00:00 2020')..acquire(type: JobLocks.typeWorker, id: '1', startedAt: now);
    dl2.dispose();
    final n1 = <String>[];
    final n2 = <String>[];
    final sess = <_FakeSession>[];
    final w1 = makeWorkers(s2, notices: n1, sessions: sess);
    final w2 = makeWorkers(s2, notices: n2, sessions: sess);
    addTearDown(() {
      w1.dispose();
      w2.dispose();
    });
    expect((await w1.recoverInterrupted()).resumed.map((e) => e.id), [1]);
    expect((await w2.recoverInterrupted()).hasItems, isFalse);
    expect(n1, hasLength(1));
    expect(n2, isEmpty);
  }, skip: Platform.isWindows ? 'POSIX only' : false, timeout: const Timeout(Duration(seconds: 45)));

  test('loop limit, missing session, launch failure, and non-resumable kinds are handled cleanly in one notice',
      () async {
    var now = DateTime(2026, 12, 29, 22, 0);
    final store = await Store.open('${tmp.path}/rules');
    addTearDown(store.close);

    void seedWorker(int id, String title, String sid, {String? kind}) {
      store.db.execute(
        "INSERT INTO workers(id, title, task, status, session_id, started, kind) VALUES (?, ?, 'task', 'running', ?, ?, ?)",
        [id, title, sid, now.millisecondsSinceEpoch, kind],
      );
      final old = JobLocks(store, clock: () => now);
      old.acquire(type: JobLocks.typeWorker, id: '$id', startedAt: now.millisecondsSinceEpoch);
      old.dispose();
    }

    seedWorker(1, 'Normal', 'sid-ok');
    seedWorker(2, 'Call', 'phone_call', kind: 'phone_call');
    seedWorker(3, 'Screen', 'antigravity:s-comp', kind: 'computer');
    seedWorker(4, 'Hook', 'sid-wh', kind: 'webhook');
    seedWorker(5, 'NoSession', 'antigravity:');
    seedWorker(6, 'FailStart', 'fail-6');

    final notices = <String>[];
    final sessions = <_FakeSession>[];
    var w = makeWorkers(
      store,
      notices: notices,
      sessions: sessions,
      clock: () => now,
      failWorkerIds: {6},
    );
    final r1 = await w.recoverInterrupted();
    expect(r1.resumed.map((e) => e.id), [1]);
    expect(r1.notResumed.map((e) => e.id), [2, 3, 4, 5, 6]);
    expect(notices, hasLength(1));
    expect(notices.single, contains('phone_call'));
    expect(notices.single, contains('computer_use'));
    expect(notices.single, contains('webhook'));
    expect(notices.single, contains('sin sesión guardada'));
    expect(notices.single, contains('falló la reanudación'));
    // Failed resume stays interrupted (NOT failed) and releases its lock.
    expect(store.db.select('SELECT status FROM workers WHERE id = 6').single['status'], 'interrupted');
    expect(store.db.select("SELECT * FROM job_locks WHERE job_type = 'worker' AND job_id = '6'"), isEmpty);
    w.dispose();

    // 2nd auto-resume for worker 1 inside 1 hour succeeds.
    now = now.add(const Duration(minutes: 10));
    notices.clear();
    w = makeWorkers(store, notices: notices, sessions: sessions, clock: () => now);
    final r2 = await w.recoverInterrupted();
    expect(r2.resumed.map((e) => e.id), [1]);
    w.dispose();

    // 3rd auto-resume inside 1 hour hits the loop limit.
    now = now.add(const Duration(minutes: 10));
    notices.clear();
    w = makeWorkers(store, notices: notices, sessions: sessions, clock: () => now);
    final r3 = await w.recoverInterrupted();
    expect(r3.resumed, isEmpty);
    expect(r3.notResumed.single.id, 1);
    expect(r3.notResumed.single.reason, contains('límite contra bucles'));
    expect(store.db.select('SELECT status FROM workers WHERE id = 1').single['status'], 'interrupted');
    w.dispose();

    // Re-run after >1 hour window expires: allowed again.
    now = now.add(const Duration(hours: 2));
    store.db.execute("UPDATE workers SET status = 'running' WHERE id = 1");
    JobLocks(store, clock: () => now)
      ..acquire(type: JobLocks.typeWorker, id: '1', startedAt: now.millisecondsSinceEpoch)
      ..dispose();
    w = makeWorkers(store, notices: notices, sessions: sessions, clock: () => now);
    final r4 = await w.recoverInterrupted();
    expect(r4.resumed.map((e) => e.id), [1]);
    w.dispose();
  });

  test('StartupRecovery handles mid-run routine (with orphan), brain turn, Telegram, and webhook in one notice',
      () async {
    final store = await Store.open('${tmp.path}/startup-all');
    addTearDown(store.close);
    final orphanCheckPid = await spawnSleeper();
    final orphanCheckStart = HostPlatform.processStartTimeSync(orphanCheckPid)!;
    final now = Store.now();

    store.db.execute(
      "INSERT INTO routines(id, name, prompt, schedule, created) VALUES (1, 'Daily Check', 'Check', '{}', ?)",
      [now],
    );
    store.db.execute(
      "INSERT INTO routine_runs(id, routine_id, due, at, status) VALUES (10, 1, ?, ?, 'ran')",
      [now, now],
    );
    // Project routine worker that should keep routine_no_update callback across resume.
    store.db.execute(
      "INSERT INTO workers(id, title, task, status, session_id, started, origin) "
      "VALUES (1, 'Routine Worker', 'Check leads', 'running', 'sid-rt', ?, 'routine 1 «Daily Check», run 10')",
      [now],
    );

    final old = JobLocks(store);
    old.acquire(type: JobLocks.typeWorker, id: '1', meta: {'title': 'Routine Worker'}, startedAt: now);
    old.acquire(
      type: JobLocks.typeRoutineRun,
      id: '10',
      childPid: orphanCheckPid,
      childStart: orphanCheckStart,
      meta: {'routine_id': 1, 'name': 'Daily Check', 'phase': 'check_script'},
      startedAt: now,
    );
    old.acquire(
      type: JobLocks.typeBrainTurn,
      id: 'main',
      meta: {'text': '¿Cómo va el deploy?', 'telegram': true},
      startedAt: now,
    );
    old.acquire(
      type: JobLocks.typeTelegramMessage,
      id: 'tg-1',
      meta: {'text': 'Pásame el resumen'},
      startedAt: now,
    );
    old.acquire(
      type: JobLocks.typeWebhookNotice,
      id: 'wh-1',
      meta: {'webhook': 'github', 'method': 'POST', 'path': '/push', 'file': '/tmp/inbox.json'},
      startedAt: now,
    );
    old.dispose();

    final notices = <String>[];
    final sessions = <_FakeSession>[];
    final w = makeWorkers(store, notices: notices, sessions: sessions);
    addTearDown(w.dispose);

    final rec = await StartupRecovery.recover(
      store: store,
      locks: w.locks,
      workers: w,
      notify: notices.add,
    );
    expect(_pidAlive(orphanCheckPid), isFalse);
    expect(rec.workers.resumed.map((e) => e.id), [1]);
    expect(sessions.single.sent.single, contains('no repitas avisos ni acciones externas'));
    expect(rec.interruptedRoutines, hasLength(1));
    expect(rec.interruptedTurns, hasLength(1));
    expect(rec.pendingTelegram, hasLength(1));
    expect(rec.pendingWebhooks, hasLength(1));
    expect(store.db.select('SELECT result FROM routine_runs WHERE id = 10').single['result'], 'interrupted by restart');
    expect(notices, hasLength(1));
    expect(notices.single, contains('Daily Check'));
    expect(notices.single, contains('¿Cómo va el deploy?'));
    expect(notices.single, contains('Pásame el resumen'));
    expect(notices.single, contains('webhook github POST /push'));
    expect(store.db.select("SELECT * FROM job_locks WHERE job_type != 'worker'"), isEmpty);
  }, skip: Platform.isWindows ? 'POSIX only' : false);

  test('upgrading from legacy v16 DB recovers only running workers once and ignores pre-existing interrupted',
      () async {
    final dbDir = '${tmp.path}/v16';
    final sOld = await Store.open(dbDir);
    sOld.close();

    // Downgrade file back to v16 schema (no job_locks, no worker_resumes).
    final raw = sq.sqlite3.open('$dbDir/minerva.db');
    final now = Store.now();
    raw.execute('''
      DROP TABLE IF EXISTS worker_resumes;
      DROP TABLE IF EXISTS job_locks;
      INSERT INTO workers(id, title, task, status, session_id, started) VALUES
        (1, 'Was Running', 't1', 'running', 'sid-run', $now),
        (2, 'Was Interrupted', 't2', 'interrupted', 'sid-int', $now),
        (3, 'Was Stopped', 't3', 'stopped', 'sid-stop', $now),
        (4, 'Was Done', 't4', 'done', 'sid-done', $now);
      PRAGMA user_version = 16;
    ''');
    raw.close();

    final upgraded = await Store.open(dbDir);
    addTearDown(upgraded.close);
    expect(upgraded.db.select('PRAGMA user_version').first.values.first, 17);

    final notices = <String>[];
    final sessions = <_FakeSession>[];
    final w = makeWorkers(upgraded, notices: notices, sessions: sessions);
    final r1 = await w.recoverInterrupted();
    expect(r1.resumed.map((e) => e.id), [1]);
    expect(r1.notResumed, isEmpty);
    expect(storeStatus(upgraded, 2), 'interrupted');
    expect(storeStatus(upgraded, 3), 'stopped');
    expect(storeStatus(upgraded, 4), 'done');
    expect(notices, hasLength(1));
    w.dispose();

    // Second boot: worker 1 is now locked by disposed w, wait — test simulates clean finish then reboot.
    upgraded.db.execute("UPDATE workers SET status = 'done' WHERE id = 1");
    upgraded.db.execute('DELETE FROM job_locks');
    final notices2 = <String>[];
    final w2 = makeWorkers(upgraded, notices: notices2, sessions: sessions);
    addTearDown(w2.dispose);
    expect((await w2.recoverInterrupted()).hasItems, isFalse);
    expect(notices2, isEmpty);
  });
}

Object? storeStatus(Store store, int id) =>
    store.db.select('SELECT status FROM workers WHERE id = ?', [id]).single['status'];
