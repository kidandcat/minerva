import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/brain/brain_session.dart';
import 'package:minerva/brain/idle_compaction.dart';

const _idle = Duration(milliseconds: 40);

// The prompt cache, scaled down like the idle wait: retries every 10 ms until 360 ms.
const _ttl = Duration(milliseconds: 400);
const _retry = Duration(milliseconds: 10);
const _margin = Duration(milliseconds: 40);

class _Brain {
  _Brain({this.idle = _idle});

  final Duration idle;
  ContextUse? use = const ContextUse(60000, 100000);
  bool quiet = true;
  bool can = true;
  int compactions = 0;
  final log = <String>[];

  late final compactor = IdleCompaction(
    settings: () => IdleCompactionSettings(idle: idle),
    contextUse: () => use,
    quiet: () => quiet,
    compact: () {
      if (!can) return false;
      compactions++;
      return true;
    },
    log: log.add,
    cacheTtl: _ttl,
    retry: _retry,
    margin: _margin,
  );
}

Future<void> _wait([int idles = 2]) => Future<void>.delayed(_idle * idles);

void main() {
  test('compacts once the idle time passes with the context over the threshold, and logs it', () async {
    final b = _Brain();
    b.compactor.activity();
    await _wait();
    expect(b.compactions, 1);
    expect(b.log.single, contains('compacting before the prompt cache expires'));
    expect(b.log.single, contains('60%'));
  });

  test('each activity starts the wait again', () async {
    final b = _Brain();
    for (var i = 0; i < 4; i++) {
      b.compactor.activity();
      await Future<void>.delayed(_idle ~/ 2);
    }
    expect(b.compactions, 0);
    await _wait();
    expect(b.compactions, 1);
  });

  test('not under the threshold, nor with no context known', () async {
    final b = _Brain()..use = const ContextUse(40000, 100000);
    b.compactor.activity();
    await _wait();
    b.use = null;
    b.compactor.activity();
    await _wait();
    expect(b.compactions, 0);
  });

  test('not while something goes on: it tries again shortly, while the cache is warm', () async {
    final b = _Brain()..quiet = false;
    b.compactor.activity();
    await _wait();
    expect(b.compactions, 0);
    expect(b.compactor.waiting, isTrue);
    b.quiet = true;
    // Well before another whole idle wait: the retry is short.
    await Future<void>.delayed(_retry * 3);
    expect(b.compactions, 1);
  });

  test('gives up when still busy as the prompt cache is about to expire, until new activity', () async {
    final b = _Brain()..quiet = false;
    b.compactor.activity();
    await Future<void>.delayed(_ttl + _idle);
    expect(b.compactions, 0);
    expect(b.log.single, contains('prompt cache'));
    expect(b.compactor.waiting, isFalse);
    b.quiet = true;
    await _wait(3);
    expect(b.compactions, 0, reason: 'the cache is cold: not compacted on it');
    b.compactor.activity();
    await _wait();
    expect(b.compactions, 1);
  });

  test('an idle wait past the cache lifetime ignores it and waits the whole time again', () async {
    final b = _Brain(idle: _ttl + _idle)..quiet = false;
    b.compactor.activity();
    await Future<void>.delayed(_ttl + _idle * 2);
    expect(b.compactions, 0);
    expect(b.log, isEmpty);
    b.quiet = true;
    await Future<void>.delayed(_ttl + _idle);
    expect(b.compactions, 1);
    expect(b.log.single, contains('compacting the conversation after'));
  });

  test('not again without new activity, even when the brain could not', () async {
    final b = _Brain()..can = false;
    b.compactor.activity();
    await _wait();
    expect(b.log.single, contains('could not'));
    b.can = true;
    await _wait(3);
    expect(b.compactions, 0, reason: 'no activity since the last try');
    b.compactor.activity();
    await _wait();
    expect(b.compactions, 1);
    await _wait(3);
    expect(b.compactions, 1);
  });

  test('settings from the store: defaults, percent and minutes, 0 turns it off', () {
    final d = IdleCompactionSettings.from();
    expect((d.threshold, d.idle, d.enabled), (0.5, const Duration(minutes: 4), true));
    expect(d.idle, lessThan(IdleCompaction.promptCacheTtl), reason: 'compacts on a warm prompt cache');
    final s = IdleCompactionSettings.from(percent: '70', minutes: '2.5');
    expect((s.threshold, s.idle), (0.7, const Duration(seconds: 150)));
    expect(IdleCompactionSettings.from(percent: '0').enabled, isFalse);
    expect(IdleCompactionSettings.from(percent: 'x', minutes: '-1').threshold, 0.5);
  });
}
