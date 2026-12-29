import 'dart:async';
import 'dart:io';

/// Diagnostic SIGTERM handler that logs the signal, runs cleanup, restores `SIG_DFL` and re-raises
/// SIGTERM so the process still exits by signal 15 (preserving launchd's
/// `KeepAlive.SuccessfulExit = false` restart semantics; exit code 0 would NOT relaunch).
class SigtermHandler {
  SigtermHandler._(this._sub);

  StreamSubscription<ProcessSignal>? _sub;
  bool _disposed = false;

  /// Installs the handler on POSIX hosts (returns null on Windows or if the signal is unsupported).
  static SigtermHandler? install({
    required void Function() onShutdown,
    IOSink? logSink,
    int? currentPid,
    void Function(int targetPid, ProcessSignal signal)? reRaise,
  }) {
    if (Platform.isWindows) return null;
    final me = currentPid ?? pid;
    final sink = logSink ?? stderr;
    final raise = reRaise ?? Process.killPid;
    var handled = false;
    late final SigtermHandler handler;
    StreamSubscription<ProcessSignal> sub;
    try {
      sub = ProcessSignal.sigterm.watch().listen((_) async {
        if (handled) return;
        handled = true;
        try {
          sink.writeln('[${DateTime.now().toIso8601String()}] minerva (pid $me): received SIGTERM; closing cleanly');
          await sink.flush().timeout(const Duration(milliseconds: 100), onTimeout: () {});
        } catch (_) {}
        try {
          onShutdown();
        } catch (_) {}
        try {
          await handler._sub?.cancel().timeout(const Duration(milliseconds: 200), onTimeout: () {});
          handler._sub = null;
        } catch (_) {}
        try {
          raise(me, ProcessSignal.sigterm);
        } catch (_) {}
      });
    } catch (_) {
      return null;
    }
    handler = SigtermHandler._(sub);
    return handler;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final sub = _sub;
    _sub = null;
    await sub?.cancel();
  }
}
