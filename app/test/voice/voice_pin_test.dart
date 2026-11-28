import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/voice_pin.dart';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('minerva-pin-test'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('only 4 to 12 digits are PINs', () {
    expect(VoicePin.valid('1234'), isTrue);
    expect(VoicePin.valid('123456789012'), isTrue);
    expect(VoicePin.valid('123'), isFalse);
    expect(VoicePin.valid('1234567890123'), isFalse);
    expect(VoicePin.valid('12a4'), isFalse);
    expect(VoicePin.valid(' 1234'), isFalse);
  });

  test('keeps only a salted hash, owner-only, and checks the PIN against it', () async {
    final path = '${tmp.path}/voice_pin.json';
    final p = VoicePin(path, iterations: 1000);
    expect(p.isSet, isFalse);
    expect(await p.verify('2468'), isFalse);
    await p.set('2468');
    expect(p.isSet, isTrue);

    final raw = File(path).readAsStringSync();
    expect(raw, isNot(contains('2468')));
    final m = jsonDecode(raw) as Map<String, dynamic>;
    expect(m['kdf'], 'pbkdf2-hmac-sha256');
    expect(m['iterations'], 1000);
    expect(base64Decode(m['salt'] as String), hasLength(16));
    expect(base64Decode(m['hash'] as String), hasLength(32));
    final mode = Process.runSync('/usr/bin/stat', ['-f', '%Lp', path]).stdout.toString().trim();
    expect(mode, '600');
    expect(File('$path.tmp').existsSync(), isFalse);

    // Read back from disk, as at the next start.
    final again = VoicePin(path);
    await again.load();
    expect(again.isSet, isTrue);
    expect(await again.verify('2468'), isTrue);
    expect(await again.verify('2469'), isFalse);

    // A new salt every time, so the same PIN does not give the same hash.
    await p.set('2468');
    final m2 = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
    expect(m2['salt'], isNot(m['salt']));
    expect(m2['hash'], isNot(m['hash']));

    await p.clear();
    expect(p.isSet, isFalse);
    expect(File(path).existsSync(), isFalse);
  });

  test('locks for a while after too many wrong PINs, even the right one', () async {
    final p = VoicePin('${tmp.path}/voice_pin.json', iterations: 1000);
    await p.set('1357');
    final t0 = DateTime(2026, 11, 28, 20);
    for (var i = 0; i < VoicePin.maxFailures - 1; i++) {
      expect(await p.verify('0000', now: t0), isFalse);
    }
    expect(p.locked(t0), isFalse);
    // A right one resets the count.
    expect(await p.verify('1357', now: t0), isTrue);
    for (var i = 0; i < VoicePin.maxFailures; i++) {
      expect(await p.verify('0000', now: t0), isFalse);
    }
    expect(p.locked(t0), isTrue);
    expect(await p.verify('1357', now: t0.add(const Duration(minutes: 4))), isFalse);
    final later = t0.add(VoicePin.lockout + const Duration(seconds: 1));
    expect(p.locked(later), isFalse);
    expect(await p.verify('1357', now: later), isTrue);
  });

  test('an unreadable file is no PIN', () async {
    final path = '${tmp.path}/voice_pin.json';
    File(path).writeAsStringSync('{"kdf": "md5", "hash": "x"}');
    final p = VoicePin(path);
    await p.load();
    expect(p.isSet, isFalse);
    File(path).writeAsStringSync('not json');
    await p.load();
    expect(p.isSet, isFalse);
  });

  test('the default rounds stay quick enough to type a PIN', () async {
    final p = VoicePin('${tmp.path}/voice_pin.json');
    final w = Stopwatch()..start();
    await p.set('8642');
    expect(await p.verify('8642'), isTrue);
    w.stop();
    // ignore: avoid_print
    print('PBKDF2 ${VoicePin.defaultIterations}: set + verify in ${w.elapsedMilliseconds} ms');
    expect(w.elapsed, lessThan(const Duration(seconds: 3)));
  });
}
