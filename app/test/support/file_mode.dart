import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Returns the octal POSIX permission bits (e.g. `'600'`, `'700'`) of [path], or `null` on Windows.
String? posixFileMode(String path) {
  if (Platform.isWindows) return null;
  final stat = File('/usr/bin/stat').existsSync() ? '/usr/bin/stat' : 'stat';
  final args = Platform.isMacOS ? ['-f', '%Lp', path] : ['-c', '%a', path];
  final r = Process.runSync(stat, args);
  if (r.exitCode != 0) {
    throw StateError('stat failed for $path (${r.exitCode}): ${r.stderr}'.trim());
  }
  return r.stdout.toString().trim();
}

/// Asserts that [path] has POSIX mode [expected] on macOS/Linux; no-op on Windows.
void expectPosixMode(String path, String expected) {
  if (Platform.isWindows) return;
  expect(posixFileMode(path), expected, reason: path);
}
