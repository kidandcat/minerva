import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/store/file_modes.dart';

String _mode(String path) => Process.runSync('/usr/bin/stat', ['-f', '%Lp', path]).stdout.toString().trim();

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('minerva-modes-test'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('tighten leaves the data to the user alone', () async {
    final dir = Directory('${tmp.path}/data/telegram')..createSync(recursive: true);
    final db = File('${tmp.path}/data/minerva.db')..writeAsStringSync('x');
    Process.runSync('/bin/chmod', ['755', dir.parent.path, dir.path]);
    Process.runSync('/bin/chmod', ['644', db.path]);
    await FileModes.tighten(dir.parent.path);
    expect(_mode(dir.parent.path), '700');
    expect(_mode(dir.path), '700');
    expect(_mode(db.path), '600');
  });

  test('the log is cut in place past its size, its tail kept, an appending writer carries on', () async {
    final log = File('${tmp.path}/Minerva.log');
    // Like launchd's StandardErrorPath: one descriptor opened for appending (O_APPEND), kept open.
    final writer = await Process.start('/bin/sh', ['-c', r'exec 3>>"$1"; while read l; do printf "$l" >&3; done', '_', log.path]);
    Future<void> write(String s) async {
      writer.stdin.writeln(s);
      await writer.stdin.flush();
      for (var i = 0; i < 100 && !(log.existsSync() && log.readAsStringSync().endsWith(s)); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    await write('a' * 900 + 'b' * 100);
    await FileModes.rotateLog(path: log.path, max: 2000, keep: 100);
    expect(log.lengthSync(), 1000);
    expect(_mode(log.path), '600');
    await write('c' * 1500);
    await FileModes.rotateLog(path: log.path, max: 2000, keep: 100);
    expect(File('${log.path}.1').readAsStringSync(), 'c' * 100);
    expect(_mode('${log.path}.1'), '600');
    expect(log.lengthSync(), 0);
    await write('after');
    await writer.stdin.close();
    await writer.exitCode;
    expect(log.readAsStringSync(), 'after');
  });
}
