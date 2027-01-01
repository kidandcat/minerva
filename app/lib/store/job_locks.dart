import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:sqlite3/sqlite3.dart' show Row;

import '../app/host_platform.dart';
import 'store.dart';

/// A persisted in-flight job lock stored in SQLite (`job_locks` table in `minerva.db`).
class JobLock {
  const JobLock({
    required this.type,
    required this.id,
    required this.instanceId,
    required this.ownerPid,
    required this.ownerStart,
    this.childPid,
    this.childStart,
    required this.startedAt,
    this.meta = const {},
    this.legacyWithoutLock = false,
  });

  factory JobLock.fromRow(Row r) {
    Map<String, Object?> meta = const {};
    final rawMeta = r['meta'] as String?;
    if (rawMeta != null && rawMeta.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawMeta);
        if (decoded is Map) {
          meta = decoded.cast<String, Object?>();
        }
      } catch (_) {}
    }
    return JobLock(
      type: r['job_type'] as String,
      id: r['job_id'] as String,
      instanceId: r['instance_id'] as String,
      ownerPid: r['owner_pid'] as int,
      ownerStart: r['owner_start'] as String,
      childPid: r['child_pid'] as int?,
      childStart: r['child_start'] as String?,
      startedAt: r['started_at'] as int,
      meta: meta,
    );
  }

  final String type;
  final String id;
  final String instanceId;
  final int ownerPid;
  final String ownerStart;
  final int? childPid;
  final String? childStart;
  final int startedAt;
  final Map<String, Object?> meta;

  /// True when inferred during the first startup after upgrading from pre-v17 (a `workers` row
  /// already in `'running'` with no corresponding `job_locks` entry).
  final bool legacyWithoutLock;
}

/// Persistent SQLite-backed locks for in-flight jobs (workers, routine runs, main brain turns,
/// pending Telegram messages and pending webhook notices).
///
/// Why SQLite (`job_locks` in `minerva.db` WAL) instead of loose `flock` files:
/// - **ACID crash & power-loss consistency**: taking/releasing a lock and updating `workers` or
///   `routine_runs` live in the same WAL database, avoiding split-brain state or torn metadata on
///   `SIGKILL` or sudden power loss.
/// - **Atomic single-winner startup claim**: `BEGIN IMMEDIATE` serializes concurrent startups so
///   two Minerva launches racing at boot never claim or resume the same interrupted job twice.
/// - **PID-reuse and dual-instance safety**: every lock stores `instance_id`, `owner_pid`,
///   `owner_start`, and optional `child_pid`/`child_start`, so a live second Minerva's jobs are
///   untouched and a recycled PID with a different start time is never misclassified or killed.
class JobLocks {
  JobLocks(
    this.store, {
    String? instanceId,
    int? ownerPid,
    String? ownerStart,
    DateTime Function()? clock,
    String? Function(int targetPid)? startTimeOfSync,
    Future<String?> Function(int targetPid)? startTimeOf,
    Future<bool> Function({required int targetPid, required String expectedStart})? terminateProcess,
  })  : instanceId = instanceId ?? _newInstanceId(),
        ownerPid = ownerPid ?? pid,
        ownerStart = ownerStart ?? HostPlatform.currentProcessStart,
        _clock = clock ?? DateTime.now,
        _hasCustomStartTimeSync = startTimeOfSync != null,
        _startTimeOfSync = startTimeOfSync ?? HostPlatform.processStartTimeSync,
        _startTimeOf = startTimeOf ?? HostPlatform.processStartTime,
        _terminateProcess = terminateProcess ??
            (({required targetPid, required expectedStart}) => HostPlatform.terminateVerifiedProcess(
                  targetPid: targetPid,
                  expectedStart: expectedStart,
                )) {
    _liveInstances.add(this.instanceId);
  }

  static const typeWorker = 'worker';
  static const typeRoutineRun = 'routine_run';
  static const typeTelegramMessage = 'telegram_message';
  static const typeBrainTurn = 'brain_turn';
  static const typeWebhookNotice = 'webhook_notice';
  static const typeDetachedReport = 'detached_report';

  /// Live [JobLocks] instances inside the current Dart VM process, so unit tests in one isolate
  /// can model both crashed/disposed owners and two simultaneously live Minerva instances while
  /// separate OS processes rely on `(ownerPid, ownerStart)`.
  static final _liveInstances = <String>{};

  final Store store;
  final String instanceId;
  final int ownerPid;
  final String ownerStart;
  final DateTime Function() _clock;
  final bool _hasCustomStartTimeSync;
  final String? Function(int targetPid) _startTimeOfSync;
  final Future<String?> Function(int targetPid) _startTimeOf;
  final Future<bool> Function({required int targetPid, required String expectedStart}) _terminateProcess;

  final _claimed = <JobLock>[];
  final _orphanOnly = <JobLock>[];
  bool _disposed = false;

  static String _newInstanceId() {
    final r = Random.secure();
    final nonce = r.nextInt(1 << 30).toRadixString(36);
    return '$pid-${DateTime.now().microsecondsSinceEpoch}-$nonce';
  }

  /// Acquires (or refreshes for this same instance) the lock for `(type, id)`.
  void acquire({
    required String type,
    required String id,
    int? childPid,
    String? childStart,
    Map<String, Object?>? meta,
    int? startedAt,
  }) {
    if (_disposed) return;
    store.db.execute(
      'INSERT INTO job_locks(job_type, job_id, instance_id, owner_pid, owner_start, child_pid, child_start, started_at, meta) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(job_type, job_id) DO UPDATE SET '
      'instance_id = excluded.instance_id, '
      'owner_pid = excluded.owner_pid, '
      'owner_start = excluded.owner_start, '
      'child_pid = excluded.child_pid, '
      'child_start = excluded.child_start, '
      'started_at = excluded.started_at, '
      'meta = excluded.meta',
      [
        type,
        id,
        instanceId,
        ownerPid,
        ownerStart,
        childPid,
        childStart,
        startedAt ?? _clock().millisecondsSinceEpoch,
        meta == null ? null : jsonEncode(meta),
      ],
    );
  }

  /// Updates the child PID and start time stored on a lock owned by this instance.
  void attachChild({
    required String type,
    required String id,
    required int? childPid,
    required String? childStart,
  }) {
    if (_disposed) return;
    store.db.execute(
      'UPDATE job_locks SET child_pid = ?, child_start = ? '
      'WHERE job_type = ? AND job_id = ? AND instance_id = ?',
      [childPid, childStart, type, id, instanceId],
    );
  }

  /// Inspects [childPid]'s OS start time asynchronously and attaches it to `(type, id)` if this
  /// instance still owns the lock.
  Future<void> attachChildPid({
    required String type,
    required String id,
    required int? childPid,
  }) async {
    if (_disposed || childPid == null || childPid <= 0) return;
    final start = await _startTimeOf(childPid);
    if (_disposed || start == null || start.isEmpty) return;
    attachChild(type: type, id: id, childPid: childPid, childStart: start);
  }

  /// Updates [meta] on a lock owned by this instance, optionally clearing its child PID fields.
  void updateMeta({
    required String type,
    required String id,
    required Map<String, Object?> meta,
    bool clearChild = false,
  }) {
    if (_disposed) return;
    if (clearChild) {
      store.db.execute(
        'UPDATE job_locks SET meta = ?, child_pid = NULL, child_start = NULL '
        'WHERE job_type = ? AND job_id = ? AND instance_id = ?',
        [jsonEncode(meta), type, id, instanceId],
      );
    } else {
      store.db.execute(
        'UPDATE job_locks SET meta = ? WHERE job_type = ? AND job_id = ? AND instance_id = ?',
        [jsonEncode(meta), type, id, instanceId],
      );
    }
  }

  /// Releases the lock for `(type, id)` only if owned by this instance.
  void release({required String type, required String id}) {
    if (_disposed) return;
    store.db.execute(
      'DELETE FROM job_locks WHERE job_type = ? AND job_id = ? AND instance_id = ?',
      [type, id, instanceId],
    );
  }

  bool _isOwnerAlive(JobLock lock, Map<int, String?> startCache) {
    if (lock.instanceId == instanceId) return !_disposed;
    if (!_hasCustomStartTimeSync &&
        lock.ownerPid == pid &&
        lock.ownerStart == HostPlatform.currentProcessStart) {
      return _liveInstances.contains(lock.instanceId);
    }
    if (lock.ownerPid <= 0 || lock.ownerStart.isEmpty) return false;
    final actual = startCache.containsKey(lock.ownerPid)
        ? startCache[lock.ownerPid]
        : (startCache[lock.ownerPid] = _startTimeOfSync(lock.ownerPid));
    return actual != null && actual == lock.ownerStart;
  }

  /// Atomically finds and claims all locks whose owning Minerva instance is no longer alive (plus
  /// any legacy `'running'` workers lacking a lock row from pre-v17 databases).
  ///
  /// Live instances' locks and workers are left untouched. Claimed locks are buffered for single
  /// consumption via [takeClaimed].
  List<JobLock> claimStale() {
    if (_disposed) return const [];
    final newlyClaimed = <JobLock>[];
    final newlyOrphans = <JobLock>[];
    final startCache = <int, String?>{};

    final db = store.db;
    db.execute('BEGIN IMMEDIATE');
    try {
      final rows = db.select(
        'SELECT job_type, job_id, instance_id, owner_pid, owner_start, child_pid, child_start, started_at, meta '
        'FROM job_locks ORDER BY started_at ASC, job_type ASC, job_id ASC',
      );
      final liveOwned = <(String, String)>{};
      final claimedWorkerIds = <String>{};

      for (final r in rows) {
        final lock = JobLock.fromRow(r);
        if (_isOwnerAlive(lock, startCache)) {
          liveOwned.add((lock.type, lock.id));
          continue;
        }
        db.execute(
          'DELETE FROM job_locks WHERE job_type = ? AND job_id = ? AND instance_id = ?',
          [lock.type, lock.id, lock.instanceId],
        );
        if (db.updatedRows == 0) continue;

        if (lock.type == typeWorker) {
          final wid = int.tryParse(lock.id);
          if (wid != null) {
            final workerRow = db.select('SELECT status FROM workers WHERE id = ?', [wid]).firstOrNull;
            if (workerRow != null && workerRow['status'] == 'running') {
              db.execute("UPDATE workers SET status = 'interrupted' WHERE id = ? AND status = 'running'", [wid]);
              claimedWorkerIds.add(lock.id);
              newlyClaimed.add(lock);
            } else if (lock.childPid != null && (lock.childStart?.isNotEmpty ?? false)) {
              newlyOrphans.add(lock);
            }
          }
        } else {
          newlyClaimed.add(lock);
        }
      }

      // First boot after upgrading from pre-v17: running workers without a lock are treated as
      // interrupted once. Workers already marked 'interrupted' before this boot are untouched.
      final legacyRunning = db.select(
        "SELECT id, started FROM workers WHERE status = 'running' ORDER BY id ASC",
      );
      for (final r in legacyRunning) {
        final wid = r['id'] as int;
        final widStr = '$wid';
        if (liveOwned.contains((typeWorker, widStr))) continue;
        db.execute("UPDATE workers SET status = 'interrupted' WHERE id = ? AND status = 'running'", [wid]);
        if (db.updatedRows > 0 && !claimedWorkerIds.contains(widStr)) {
          newlyClaimed.add(JobLock(
            type: typeWorker,
            id: widStr,
            instanceId: 'legacy',
            ownerPid: 0,
            ownerStart: '',
            startedAt: r['started'] as int,
            legacyWithoutLock: true,
          ));
        }
      }

      db.execute('COMMIT');
    } catch (_) {
      try {
        db.execute('ROLLBACK');
      } catch (_) {}
      rethrow;
    }

    _claimed.addAll(newlyClaimed);
    _orphanOnly.addAll(newlyOrphans);
    return newlyClaimed;
  }

  /// Removes and returns buffered claimed locks, optionally filtered by [type].
  List<JobLock> takeClaimed([String? type]) {
    if (type == null) {
      final out = List<JobLock>.from(_claimed);
      _claimed.clear();
      return out;
    }
    final out = <JobLock>[];
    _claimed.removeWhere((lock) {
      if (lock.type == type) {
        out.add(lock);
        return true;
      }
      return false;
    });
    return out;
  }

  /// Removes and returns dead-owner locks whose parent job row was no longer `'running'` but
  /// still recorded a child PID to verify and clean up.
  List<JobLock> takeOrphanOnly() {
    final out = List<JobLock>.from(_orphanOnly);
    _orphanOnly.clear();
    return out;
  }

  /// Terminates [lock]'s child process only after verifying both PID and OS start time match.
  Future<bool> terminateOrphanIfAlive(JobLock lock) async {
    final cpid = lock.childPid;
    final cstart = lock.childStart;
    if (cpid == null || cpid <= 0 || cstart == null || cstart.isEmpty) return false;
    return _terminateProcess(targetPid: cpid, expectedStart: cstart);
  }

  /// Removes this instance from the in-process liveness registry WITHOUT deleting SQLite rows,
  /// so any still-running jobs remain locked until shutdown completes or the next boot recovers.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _liveInstances.remove(instanceId);
  }
}
