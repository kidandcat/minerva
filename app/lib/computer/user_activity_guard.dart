import 'dart:async';

import 'computer.dart';

/// A snapshot of recent real human input from the native activity monitor.
class UserActivitySnapshot {
  const UserActivitySnapshot({
    required this.seq,
    required this.idle,
    this.kinds = const [],
    this.monitoring = false,
    this.mode = 'stopped',
  });

  factory UserActivitySnapshot.fromMap(Map<Object?, Object?> m) => UserActivitySnapshot(
        seq: (m['seq'] as num?)?.toInt() ?? 0,
        idle: Duration(milliseconds: ((m['idleMs'] as num?)?.toInt() ?? 0).clamp(0, 86400000)),
        kinds: [
          for (final k in (m['kinds'] as List?) ?? const [])
            if (k is String && k.isNotEmpty) k,
        ],
        monitoring: m['monitoring'] == true,
        mode: m['mode'] as String? ?? 'unknown',
      );

  /// Monotonic counter incremented on every real human input event.
  final int seq;

  /// Time elapsed since the last real human input event.
  final Duration idle;

  /// Distinct event kinds seen since the queried `sinceSeq` (e.g. `mouse`, `click`, `scroll`, `keyboard`).
  final List<String> kinds;

  /// Whether the native monitor is actively running.
  final bool monitoring;

  /// Native backend mode (`listenOnly`, `defaultTap`, `mouseOnly`, `hidFallback`, `stopped`).
  final String mode;

  bool get unsupported => mode == 'unsupported';
}

/// Source of native human input activity signals (injectable for deterministic tests).
abstract interface class UserActivitySource {
  /// Starts monitoring; returns the initial snapshot, or `null` when unsupported on this platform.
  Future<UserActivitySnapshot?> start();

  /// Stops monitoring.
  Future<void> stop();

  /// Queries current activity, reporting distinct kinds since [sinceSeq]; `null` when unsupported.
  Future<UserActivitySnapshot?> query({int? sinceSeq});
}

/// [UserActivitySource] backed by the `minerva/computer` method channel.
class ComputerUserActivitySource implements UserActivitySource {
  ComputerUserActivitySource(this._computer);

  final Computer _computer;
  bool _unsupported = false;

  @override
  Future<UserActivitySnapshot?> start() async {
    if (_unsupported) return null;
    final snap = await _computer.startActivityMonitor();
    if (snap == null || snap.unsupported) {
      _unsupported = true;
      return null;
    }
    return snap;
  }

  @override
  Future<void> stop() async {
    if (_unsupported) return;
    await _computer.stopActivityMonitor();
  }

  @override
  Future<UserActivitySnapshot?> query({int? sinceSeq}) async {
    if (_unsupported) return null;
    final snap = await _computer.userActivity(sinceSeq: sinceSeq);
    if (snap == null || snap.unsupported) {
      _unsupported = true;
      return null;
    }
    return snap;
  }
}

/// Outcome of checking [UserActivityGuard] before an action or observation.
enum YieldDecision {
  /// Safe to run the action or observation now.
  proceed,

  /// The user interacted since the last observation; caller must re-observe before acting.
  reobserve,

  /// The user kept interacting past [UserActivityGuard.maxWait].
  timedOut,

  /// The guard was disposed while waiting for the user to become idle.
  cancelled,
}

/// Result returned by [UserActivityGuard] gate methods.
class YieldOutcome {
  const YieldOutcome({
    required this.decision,
    this.baselineSeq,
    this.waited = false,
    this.userInteracted = false,
    this.midAction = false,
    this.kinds = const [],
  });

  final YieldDecision decision;

  /// Activity sequence to pass down to native actions for mid-action interruption checks.
  final int? baselineSeq;

  /// Whether Minerva waited for the user to become idle.
  final bool waited;

  /// Whether real human input happened since the last observation.
  final bool userInteracted;

  /// Whether the yield happened mid-action (after native returned `user_active`).
  final bool midAction;

  /// Distinct human input kinds seen (`mouse`, `click`, `scroll`, `keyboard`).
  final List<String> kinds;
}

/// Coordinates yielding control whenever the user moves the mouse, clicks, scrolls or types,
/// resuming once they stay idle for [idleThreshold] (~2.8 s) and forcing re-observation whenever
/// state may have changed since the agent last looked.
class UserActivityGuard {
  UserActivityGuard({
    required this.source,
    this.idleThreshold = defaultIdleThreshold,
    this.pollInterval = defaultPollInterval,
    this.maxWait = defaultMaxWait,
    this.onYieldChange,
    DateTime Function()? now,
    Future<void> Function(Duration)? wait,
  })  : _now = now ?? DateTime.now,
        _wait = wait ?? Future<void>.delayed;

  /// Default idle duration before resuming after human activity (within 2.5–3 s).
  static const defaultIdleThreshold = Duration(milliseconds: 2800);
  static const defaultPollInterval = Duration(milliseconds: 120);
  static const defaultMaxWait = Duration(seconds: 120);

  final UserActivitySource source;
  final Duration idleThreshold;
  final Duration pollInterval;
  final Duration maxWait;
  final void Function(bool yielding, List<String> kinds)? onYieldChange;
  final DateTime Function() _now;
  final Future<void> Function(Duration) _wait;

  final _cancelCompleter = Completer<void>();
  bool _startAttempted = false;
  bool _started = false;
  bool _unsupported = false;
  bool _disposed = false;
  int _observedSeq = 0;

  /// Whether monitoring is active on this platform.
  bool get active => _started && !_unsupported && !_disposed;

  /// Last sequence marked as observed by the agent.
  int get observedSeq => _observedSeq;

  /// Starts the underlying monitor once (idempotent). Returns true when supported and active.
  Future<bool> ensureStarted() async {
    if (_disposed || _unsupported) return false;
    if (_startAttempted) return _started;
    _startAttempted = true;
    final snap = await source.start();
    if (_disposed) {
      if (snap != null && !snap.unsupported) await source.stop();
      return false;
    }
    if (snap == null || snap.unsupported) {
      _unsupported = true;
      return false;
    }
    _started = true;
    _observedSeq = snap.seq;
    return true;
  }

  /// Queries the latest activity snapshot (null when unsupported or disposed).
  Future<UserActivitySnapshot?> snapshot({int? sinceSeq}) async {
    if (!await ensureStarted()) return null;
    final snap = await source.query(sinceSeq: sinceSeq ?? _observedSeq);
    if (snap == null || snap.unsupported) {
      _unsupported = true;
      _started = false;
      return null;
    }
    return snap;
  }

  /// Records that the agent just captured a fresh observation at sequence [seq].
  void markObserved(int? seq) {
    if (seq != null && seq > _observedSeq) {
      _observedSeq = seq;
    }
  }

  /// Gate run before capturing `screen` or `ui_tree`. Waits until the user is idle if they are
  /// actively interacting so the observation reflects the settled state after their changes.
  Future<YieldOutcome> beforeObservation() async {
    if (_disposed) return const YieldOutcome(decision: YieldDecision.cancelled);
    if (!await ensureStarted()) return const YieldOutcome(decision: YieldDecision.proceed);

    final snap = await snapshot(sinceSeq: _observedSeq);
    if (snap == null) return const YieldOutcome(decision: YieldDecision.proceed);
    if (snap.idle >= idleThreshold) {
      return YieldOutcome(
        decision: YieldDecision.proceed,
        baselineSeq: snap.seq,
        userInteracted: snap.seq > _observedSeq,
        kinds: snap.kinds,
      );
    }

    final waited = await _waitUntilIdle(initialSnap: snap);
    if (waited.decision != YieldDecision.proceed) return waited;
    final finalSeq = waited.baselineSeq ?? snap.seq;
    return YieldOutcome(
      decision: YieldDecision.proceed,
      baselineSeq: finalSeq,
      waited: true,
      userInteracted: finalSeq > _observedSeq,
      kinds: waited.kinds,
    );
  }

  /// Gate run before mutating actions or pixel-dependent calls (`zoom`).
  /// Waits if the user is active, and returns [YieldDecision.reobserve] whenever any real human
  /// input occurred since the last observation (`seq > _observedSeq`).
  Future<YieldOutcome> beforeAction() async {
    if (_disposed) return const YieldOutcome(decision: YieldDecision.cancelled);
    if (!await ensureStarted()) return const YieldOutcome(decision: YieldDecision.proceed);

    final snap = await snapshot(sinceSeq: _observedSeq);
    if (snap == null) return const YieldOutcome(decision: YieldDecision.proceed);

    if (snap.idle < idleThreshold) {
      final waited = await _waitUntilIdle(initialSnap: snap);
      if (waited.decision != YieldDecision.proceed) return waited;
      final finalSeq = waited.baselineSeq ?? snap.seq;
      if (finalSeq > _observedSeq) {
        return YieldOutcome(
          decision: YieldDecision.reobserve,
          baselineSeq: finalSeq,
          waited: true,
          userInteracted: true,
          kinds: waited.kinds,
        );
      }
      return YieldOutcome(
        decision: YieldDecision.proceed,
        baselineSeq: finalSeq,
        waited: true,
      );
    }

    if (snap.seq > _observedSeq) {
      return YieldOutcome(
        decision: YieldDecision.reobserve,
        baselineSeq: snap.seq,
        waited: false,
        userInteracted: true,
        kinds: snap.kinds,
      );
    }

    return YieldOutcome(
      decision: YieldDecision.proceed,
      baselineSeq: snap.seq,
    );
  }

  /// Called when a native action throws `user_active` mid-execution: waits until the user
  /// stays idle for [idleThreshold], then instructs the caller to re-observe before continuing.
  Future<YieldOutcome> afterMidActionInterruption() async {
    if (_disposed) return const YieldOutcome(decision: YieldDecision.cancelled, midAction: true);
    if (!await ensureStarted()) {
      return const YieldOutcome(
        decision: YieldDecision.reobserve,
        userInteracted: true,
        midAction: true,
      );
    }

    final raw = await snapshot(sinceSeq: _observedSeq);
    final initial = raw == null
        ? UserActivitySnapshot(seq: _observedSeq + 1, idle: Duration.zero, monitoring: true)
        : (raw.idle < idleThreshold
            ? raw
            : UserActivitySnapshot(
                seq: raw.seq,
                idle: Duration.zero,
                kinds: raw.kinds,
                monitoring: raw.monitoring,
                mode: raw.mode,
              ));

    final waited = await _waitUntilIdle(initialSnap: initial);
    if (waited.decision != YieldDecision.proceed) {
      return YieldOutcome(
        decision: waited.decision,
        baselineSeq: waited.baselineSeq,
        waited: waited.waited,
        userInteracted: true,
        midAction: true,
        kinds: waited.kinds,
      );
    }

    return YieldOutcome(
      decision: YieldDecision.reobserve,
      baselineSeq: waited.baselineSeq,
      waited: true,
      userInteracted: true,
      midAction: true,
      kinds: waited.kinds,
    );
  }

  Future<YieldOutcome> _waitUntilIdle({required UserActivitySnapshot initialSnap}) async {
    final start = _now();
    final seenKinds = <String>{...initialSnap.kinds};
    var current = initialSnap;
    var notified = false;
    try {
      onYieldChange?.call(true, List.unmodifiable(seenKinds));
      notified = true;

      while (true) {
        if (_disposed) {
          return YieldOutcome(
            decision: YieldDecision.cancelled,
            baselineSeq: current.seq,
            waited: true,
            userInteracted: current.seq > _observedSeq,
            kinds: List.unmodifiable(seenKinds),
          );
        }

        final elapsed = _now().difference(start);
        final remainingMax = maxWait - elapsed;
        if (remainingMax <= Duration.zero) {
          return YieldOutcome(
            decision: YieldDecision.timedOut,
            baselineSeq: current.seq,
            waited: true,
            userInteracted: current.seq > _observedSeq,
            kinds: List.unmodifiable(seenKinds),
          );
        }

        final remainingIdle = idleThreshold - current.idle;
        var step = remainingIdle < pollInterval ? remainingIdle : pollInterval;
        if (step > remainingMax) step = remainingMax;
        if (step < const Duration(milliseconds: 1)) {
          step = const Duration(milliseconds: 1);
        }

        final cancelled = await _sleepOrCancel(step);
        if (cancelled || _disposed) {
          return YieldOutcome(
            decision: YieldDecision.cancelled,
            baselineSeq: current.seq,
            waited: true,
            userInteracted: current.seq > _observedSeq,
            kinds: List.unmodifiable(seenKinds),
          );
        }

        final next = await snapshot(sinceSeq: _observedSeq);
        if (next == null) {
          return YieldOutcome(
            decision: YieldDecision.proceed,
            baselineSeq: current.seq,
            waited: true,
            userInteracted: current.seq > _observedSeq,
            kinds: List.unmodifiable(seenKinds),
          );
        }
        seenKinds.addAll(next.kinds);
        current = next;

        if (current.idle >= idleThreshold) {
          return YieldOutcome(
            decision: YieldDecision.proceed,
            baselineSeq: current.seq,
            waited: true,
            userInteracted: current.seq > _observedSeq,
            kinds: List.unmodifiable(seenKinds),
          );
        }
      }
    } finally {
      if (notified) {
        onYieldChange?.call(false, List.unmodifiable(seenKinds));
      }
    }
  }

  Future<bool> _sleepOrCancel(Duration duration) async {
    if (_disposed || _cancelCompleter.isCompleted) return true;
    final done = Completer<bool>();
    unawaited(_wait(duration).then((_) {
      if (!done.isCompleted) done.complete(false);
    }, onError: (_) {
      if (!done.isCompleted) done.complete(false);
    }));
    unawaited(_cancelCompleter.future.then((_) {
      if (!done.isCompleted) done.complete(true);
    }));
    return done.future;
  }

  /// Releases any in-flight wait immediately and stops the native monitor if started.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    if (!_cancelCompleter.isCompleted) _cancelCompleter.complete();
    if (_started) {
      _started = false;
      await source.stop();
    }
  }

  /// Formats human input [kinds] for notes sent to the computer-use model.
  static String describeKinds(List<String> kinds) {
    if (kinds.isEmpty) return 'input';
    const order = ['mouse', 'click', 'scroll', 'keyboard'];
    final set = kinds.toSet();
    final ordered = [
      for (final k in order)
        if (set.contains(k)) k,
      for (final k in kinds)
        if (!order.contains(k)) k,
    ];
    return ordered.join(', ');
  }
}
