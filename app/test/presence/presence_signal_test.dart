import 'dart:math' as math;
import 'dart:typed_data';

import 'package:minerva/presence/presence.dart';
import 'package:flutter_test/flutter_test.dart';

const int _rate = 16000;
const int _chunk = 512; // 32 ms at 16 kHz

class _FakeClock {
  Duration now = Duration.zero;
  Duration call() => now;
}

Float32List _sine(double freq, double amp, int offset) {
  final out = Float32List(_chunk);
  for (var i = 0; i < _chunk; i++) {
    out[i] = amp * math.sin(2 * math.pi * freq * (offset + i) / _rate);
  }
  return out;
}

/// Feeds [chunks] chunks, advancing the fake clock and ticking like a view.
void _feed(
  PresenceSignal s,
  _FakeClock clock,
  int chunks,
  Float32List Function(int offset) gen,
) {
  for (var c = 0; c < chunks; c++) {
    clock.now += const Duration(milliseconds: 32);
    s.addAudio(gen(c * _chunk), _rate);
    s.tick();
  }
}

void main() {
  test('silence keeps level and bands near zero', () {
    final clock = _FakeClock();
    final s = PresenceSignal(clock: clock.call);
    _feed(s, clock, 30, (_) => Float32List(_chunk));
    expect(s.level, lessThan(0.01));
    for (final b in s.bands) {
      expect(b, lessThan(0.01));
    }
  });

  test('1 kHz sine at 0.5 amplitude: high level, energy in the 1 kHz band', () {
    final clock = _FakeClock();
    final s = PresenceSignal(clock: clock.call);
    _feed(s, clock, 30, (o) => _sine(1000, 0.5, o));
    expect(s.level, greaterThan(0.85));
    expect(s.bands.length, PresenceSignal.bandCount);

    // Bands are log-spaced 100 Hz..8 kHz: 1 kHz falls in band 4.
    var maxIndex = 0;
    for (var i = 1; i < s.bands.length; i++) {
      if (s.bands[i] > s.bands[maxIndex]) maxIndex = i;
    }
    expect(maxIndex, 4);
    expect(s.bands[4], greaterThan(0.8));
    for (var i = 0; i < s.bands.length; i++) {
      if (i != 4) expect(s.bands[i], lessThan(0.3), reason: 'band $i');
    }
  });

  test('works at 48 kHz too (different bin mapping)', () {
    final clock = _FakeClock();
    final s = PresenceSignal(clock: clock.call);
    for (var c = 0; c < 40; c++) {
      clock.now += const Duration(milliseconds: 32);
      final chunk = Float32List(1536);
      for (var i = 0; i < chunk.length; i++) {
        chunk[i] = 0.5 * math.sin(2 * math.pi * 1000 * (c * 1536 + i) / 48000);
      }
      s.addAudio(chunk, 48000);
    }
    var maxIndex = 0;
    for (var i = 1; i < s.bands.length; i++) {
      if (s.bands[i] > s.bands[maxIndex]) maxIndex = i;
    }
    expect(maxIndex, 4);
  });

  test('decays toward zero when audio stops', () {
    final clock = _FakeClock();
    final s = PresenceSignal(clock: clock.call);
    _feed(s, clock, 30, (o) => _sine(1000, 0.5, o));
    final lit = s.level;
    expect(lit, greaterThan(0.85));

    // A frame shortly after the last chunk: still within the stale window.
    clock.now += const Duration(milliseconds: 16);
    s.tick();
    expect(s.level, closeTo(lit, 1e-9));

    // Two seconds of frames with no audio.
    for (var i = 0; i < 120; i++) {
      clock.now += const Duration(milliseconds: 16);
      s.tick();
    }
    expect(s.level, lessThan(0.01));
    for (final b in s.bands) {
      expect(b, lessThan(0.01));
    }
  });

  test('mode setter notifies only on change', () {
    final s = PresenceSignal();
    var calls = 0;
    s.addListener(() => calls++);
    s.mode = PresenceMode.listening;
    s.mode = PresenceMode.listening;
    s.mode = PresenceMode.speaking;
    expect(calls, 2);
    expect(s.mode, PresenceMode.speaking);
  });

  test('workers take free rings, keep them, and count their ends', () {
    final s = PresenceSignal();
    var calls = 0;
    s.addListener(() => calls++);
    List<bool> on() => [for (var i = 0; i < PresenceSignal.maxWorkers; i++) s.workerOn(i)];
    expect(on(), everyElement(isFalse));
    s.workers = [7, 8];
    expect(on().take(3), [true, true, false]);
    s.workers = [7, 8];
    expect(calls, 1);
    // 7 ends: its ring frees and flares; 8 keeps ring 1.
    s.workers = [8];
    expect(on().take(2), [false, true]);
    expect([s.workerEnds(0), s.workerEnds(1)], [1, 0]);
    // One ring per worker, up to the cap; past it, newer ones wait.
    final many = [8, for (var id = 100; id < 100 + PresenceSignal.maxWorkers; id++) id];
    s.workers = many;
    expect(on(), everyElement(isTrue));
    expect(on().where((x) => x).length, PresenceSignal.maxWorkers);
    // 100 (ring 0) ends: the one that waited takes its ring, nothing else moves.
    s.workers = many.where((id) => id != 100);
    expect(on(), everyElement(isTrue));
    expect(s.workerEnds(0), 2);
    expect([for (var i = 1; i < PresenceSignal.maxWorkers; i++) s.workerEnds(i)], everyElement(0));
    s.workers = [];
    expect(on(), everyElement(isFalse));
    expect([for (var i = 0; i < PresenceSignal.maxWorkers; i++) s.workerEnds(i)], everyElement(greaterThan(0)));
    s.dispose();
  });

  test('activity bumps and decays', () {
    final clock = _FakeClock();
    final s = PresenceSignal(clock: clock.call);
    s.bumpActivity(0.5);
    expect(s.activity, 0.5);
    clock.now += const Duration(seconds: 5);
    s.tick();
    expect(s.activity, lessThan(0.01));
  });

  test('showVoice keeps the last confidence, clamped, and counts the utterances', () {
    final s = PresenceSignal();
    var calls = 0;
    s.addListener(() => calls++);
    expect(s.voiceSeq, 0);
    s.showVoice(0.8);
    expect([s.voiceConfidence, s.voiceSeq, calls], [0.8, 1, 1]);
    s.showVoice(0.8);
    expect(s.voiceSeq, 2);
    s.showVoice(1.7);
    expect(s.voiceConfidence, 1.0);
    s.showVoice(-1);
    expect(s.voiceConfidence, 0.0);
    s.dispose();
  });

  test('cue counts the wake word cues and tells the views', () {
    final s = PresenceSignal();
    var calls = 0;
    s.addListener(() => calls++);
    expect(s.cueSeq, 0);
    s.cue();
    s.cue();
    expect([s.cueSeq, calls], [2, 2]);
    s.dispose();
  });

  test('micMuted setter notifies only on change', () {
    final s = PresenceSignal();
    var calls = 0;
    s.addListener(() => calls++);
    expect(s.micMuted, isFalse);
    s.micMuted = false;
    expect(calls, 0);
    s.micMuted = true;
    expect([s.micMuted, calls], [true, 1]);
    s.micMuted = true;
    expect(calls, 1);
    s.micMuted = false;
    expect([s.micMuted, calls], [false, 2]);
    s.dispose();
  });
}
