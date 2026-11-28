import 'dart:async';
import 'dart:io';

/// Keeps Minerva's files to the user alone, and its log from growing without end.
///
/// `~/Library` is already 0700, but a backup, a sync client or a copy to another disk keeps each
/// file's own mode and drops that parent, so the data (the conversation history, memories, the
/// vault) and the log (every utterance heard) carry their own 0700 / 0600.
abstract final class FileModes {
  /// Where the LaunchAgent sends Minerva's stdout and stderr (tool/install_macos_service.sh).
  static String get logPath => '${Platform.environment['HOME']}/Library/Logs/Minerva.log';

  /// Over this the log is rotated: its tail goes to `Minerva.log.1` and it starts again.
  static const maxLog = 20 << 20;

  /// How much of it `Minerva.log.1` keeps.
  static const keepLog = 4 << 20;

  /// Takes group and other permissions off everything in [dataDir].
  static Future<void> tighten(String dataDir) async {
    try {
      final r = await Process.run('/bin/chmod', ['-R', 'go-rwx', dataDir]);
      if (r.exitCode != 0) stderr.writeln('file modes: chmod $dataDir: ${r.stderr}'.trim());
    } catch (e) {
      stderr.writeln('file modes: $e');
    }
  }

  /// Makes the log 0600 and rotates it when it is over [max] bytes. The LaunchAgent keeps it open
  /// for appending, so it is cut in place (truncated), never renamed: the writer carries on at
  /// its new end.
  static Future<void> rotateLog({String? path, int max = maxLog, int keep = keepLog}) async {
    final log = File(path ?? logPath);
    try {
      if (!await log.exists()) return;
      await Process.run('/bin/chmod', ['600', log.path]);
      final size = await log.length();
      if (size <= max) return;
      final old = File('${log.path}.1');
      final raf = await log.open(mode: FileMode.append);
      try {
        final from = size > keep ? size - keep : 0;
        await raf.setPosition(from);
        final tail = await raf.read(size - from);
        await old.writeAsString('');
        await Process.run('/bin/chmod', ['600', old.path]);
        await old.writeAsBytes(tail, flush: true);
        await raf.truncate(0);
      } finally {
        await raf.close();
      }
      stderr.writeln('log: rotated at ${size >> 20} MB (its last ${keep >> 20} MB are in ${old.path})');
    } catch (e) {
      stderr.writeln('log: could not rotate: $e');
    }
  }

  /// [rotateLog] now and every hour.
  static Timer keepLogSmall() {
    unawaited(rotateLog());
    return Timer.periodic(const Duration(hours: 1), (_) => unawaited(rotateLog()));
  }
}
