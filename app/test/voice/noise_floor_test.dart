import 'dart:math' show Random, pi, sin;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/voice/noise_floor.dart';

Float32List _toneFrame(double rms, {int length = 512, double freqHz = 300}) {
  // Sine wave has peak = rms * sqrt(2).
  final peak = rms * 1.4142135623730951;
  final out = Float32List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (peak * sin(2 * pi * freqHz * i / 16000)).toDouble();
  }
  return out;
}

Float32List _noiseFrame(double rms, Random rng, {int length = 512}) {
  // Uniform [-a, a] has std = a / sqrt(3); normalize exactly to requested RMS.
  final out = Float32List(length);
  for (var i = 0; i < length; i++) {
    out[i] = rng.nextDouble() * 2 - 1;
  }
  final cur = NoiseFloorGate.rmsOf(out);
  if (cur > 0) {
    final scale = rms / cur;
    for (var i = 0; i < length; i++) {
      out[i] *= scale;
    }
  }
  return out;
}

void main() {
  group('NoiseFloorGate', () {
    test('stays closed on pure silence and faint self-noise, keeping floor at minFloor', () {
      final gate = NoiseFloorGate();
      final rng = Random(1);

      for (var i = 0; i < 60; i++) {
        final out = gate.process(Float32List(512));
        expect(gate.isOpen, isFalse);
        expect(NoiseFloorGate.rmsOf(out), 0.0);
      }
      expect(gate.floor, gate.minFloor);

      // Faint room hiss below openThreshold stays gated.
      for (var i = 0; i < 40; i++) {
        final out = gate.process(_noiseFrame(0.002, rng));
        expect(gate.isOpen, isFalse);
        expect(NoiseFloorGate.rmsOf(out), 0.0);
      }
      expect(gate.floor, closeTo(0.002, 0.0006));
    });

    test('opens immediately for soft speech in a quiet room and preserves audio untouched', () {
      final gate = NoiseFloorGate();
      final rng = Random(2);

      for (var i = 0; i < 50; i++) {
        gate.process(_noiseFrame(0.001, rng));
      }
      expect(gate.floor, gate.minFloor);

      // Soft voice (~0.012 RMS, -38 dBFS) opens on the very first frame at full gain.
      final softVoice = _toneFrame(0.012);
      final out1 = gate.process(softVoice, speechActive: false);
      expect(gate.isOpen, isTrue);
      expect(gate.gain, 1.0);
      expect(NoiseFloorGate.rmsOf(out1), greaterThan(0.005));

      final out2 = gate.process(softVoice, speechActive: true);
      expect(identical(out2, softVoice), isTrue, reason: 'open gate must pass steady speech unmodified');
    });

    test('calibrates to steady background noise, passes speech on top, and closes smoothly after speech', () {
      final gate = NoiseFloorGate();
      final rng = Random(3);
      const bgRms = 0.016;

      // Feed ~2.5 s of steady background noise (not speech): floor calibrates and gate closes.
      for (var i = 0; i < 90; i++) {
        gate.process(_noiseFrame(bgRms, rng), speechActive: false);
      }
      expect(gate.floor, closeTo(bgRms, 0.0025));
      expect(gate.isOpen, isFalse);
      expect(NoiseFloorGate.rmsOf(gate.process(_noiseFrame(bgRms, rng), speechActive: false)), 0.0);

      // Speech on top of background noise opens immediately and passes unmodified.
      final speech = _toneFrame(0.09);
      gate.process(speech, speechActive: false);
      expect(gate.isOpen, isTrue);
      final floorDuringSpeech = gate.floor;
      for (var i = 0; i < 30; i++) {
        final out = gate.process(speech, speechActive: true);
        expect(gate.isOpen, isTrue);
        expect(NoiseFloorGate.rmsOf(out), closeTo(0.09, 0.002));
      }
      expect(gate.floor, floorDuringSpeech, reason: 'speechActive must freeze ambient floor updates');

      // Speech ends, room returns to steady bgRms: stays open for hangoverFrames, then fades to silence.
      for (var i = 0; i < gate.hangoverFrames; i++) {
        gate.process(_noiseFrame(bgRms, rng), speechActive: true);
        expect(gate.isOpen, isTrue, reason: 'hangover frame $i must keep trailing word endings open');
      }
      // Next frame closes the gate and starts the smooth fade-out.
      final fade1 = gate.process(_noiseFrame(bgRms, rng), speechActive: true);
      expect(gate.isOpen, isFalse);
      expect(gate.gain, lessThan(1.0));
      expect(NoiseFloorGate.rmsOf(fade1), lessThan(bgRms));

      // Within a couple of frames, output reaches pure silence so Silero VAD closes fast.
      Float32List tail = fade1;
      for (var i = 0; i < 4; i++) {
        tail = gate.process(_noiseFrame(bgRms, rng), speechActive: false);
      }
      expect(gate.gain, 0.0);
      expect(NoiseFloorGate.rmsOf(tail), 0.0);
    });

    test('hysteresis keeps gate open for soft syllables between closeThreshold and openThreshold', () {
      final gate = NoiseFloorGate(initialFloor: 0.01);
      // With floor=0.01: openThreshold=0.022, closeThreshold=0.0145.
      expect(gate.openThreshold, closeTo(0.022, 1e-6));
      expect(gate.closeThreshold, closeTo(0.0145, 1e-6));

      // Mid-level frame (0.018) does NOT open a closed gate.
      gate.process(_toneFrame(0.018), speechActive: false);
      expect(gate.isOpen, isFalse);

      // Louder onset opens the gate.
      gate.process(_toneFrame(0.05), speechActive: false);
      expect(gate.isOpen, isTrue);

      // Once open, sustained soft word ending at 0.018 (> closeThreshold) stays open past hangoverFrames.
      for (var i = 0; i < gate.hangoverFrames + 6; i++) {
        final out = gate.process(_toneFrame(0.018), speechActive: true);
        expect(gate.isOpen, isTrue);
        expect(NoiseFloorGate.rmsOf(out), closeTo(0.018, 0.001));
      }
    });

    test('adapts up when room noise rises, adapts down quickly when noise stops, and ignores brief spikes', () {
      final gate = NoiseFloorGate();
      final rng = Random(4);

      // Start quiet.
      for (var i = 0; i < 50; i++) {
        gate.process(_noiseFrame(0.002, rng));
      }
      final quietFloor = gate.floor;
      expect(quietFloor, closeTo(0.002, 0.0005));

      // Brief 0.5 s burst (16 frames) does not inflate the rolling low-percentile floor.
      for (var i = 0; i < 16; i++) {
        gate.process(_noiseFrame(0.03, rng));
      }
      expect(gate.floor, closeTo(quietFloor, 0.0005));

      // Sustained fan/AC turns on (0.02 RMS): floor rises and closes gate automatically.
      for (var i = 0; i < 100; i++) {
        gate.process(_noiseFrame(0.02, rng));
      }
      expect(gate.floor, greaterThan(0.016));
      expect(gate.isOpen, isFalse);

      // Fan turns off (0.002 RMS): floor drops quickly (~0.6 s) without bouncing back up.
      for (var i = 0; i < 25; i++) {
        gate.process(_noiseFrame(0.002, rng));
      }
      expect(gate.floor, lessThan(0.004));
      for (var i = 0; i < 30; i++) {
        gate.process(_noiseFrame(0.002, rng));
      }
      expect(gate.floor, closeTo(0.002, 0.0006));
    });

    test('clamps floor at maxFloor under constant loud music so clear speech still gets through', () {
      final gate = NoiseFloorGate();
      final rng = Random(5);

      for (var i = 0; i < 140; i++) {
        gate.process(_noiseFrame(0.09, rng), speechActive: false);
      }
      expect(gate.floor, lessThanOrEqualTo(gate.maxFloor));
      expect(gate.floor, closeTo(gate.maxFloor, 0.002));

      // Clear speech above openThreshold (maxFloor * openRatio = 0.077) still opens the gate.
      final clearSpeech = _toneFrame(0.11);
      final out = gate.process(clearSpeech, speechActive: false);
      expect(gate.isOpen, isTrue);
      expect(NoiseFloorGate.rmsOf(out), greaterThan(0.05));
    });

    test('resetGate closes gate while keeping calibrated floor, resetAll clears floor too', () {
      final gate = NoiseFloorGate();
      final rng = Random(6);

      for (var i = 0; i < 90; i++) {
        gate.process(_noiseFrame(0.015, rng));
      }
      expect(gate.floor, greaterThan(0.012));

      gate.process(_toneFrame(0.1), speechActive: false);
      expect(gate.isOpen, isTrue);
      final beforeReset = gate.floor;

      gate.resetGate();
      expect(gate.isOpen, isFalse);
      expect(gate.gain, 0.0);
      expect(gate.floor, beforeReset);

      gate.resetAll();
      expect(gate.floor, gate.minFloor);
    });
  });
}
