import 'dart:math' show max, min, sqrt;
import 'dart:typed_data';

/// Adaptive ambient noise floor calibrator and soft hysteresis gate placed before Silero VAD.
///
/// Tracks the room's background RMS level continuously on non-speech frames using a rolling
/// low-percentile ([percentile], default 20th) combined with an asymmetric EMA:
/// - Drops quickly ([downAlpha]) when the room gets quieter so soft speech is picked up right away.
/// - Rises slowly ([upAlpha]) only after sustained elevated non-speech noise shifts the rolling
///   low-percentile upward, so transient sounds and speech onsets do not inflate the floor.
/// - Freezes while [speechActive] is true so speech energy and macOS VoiceProcessingIO AGC dips
///   between words do not corrupt the calibrated room floor.
/// - Clamped to [[minFloor], [maxFloor]] so dead silence never makes the gate hypersensitive and
///   constant loud music/noise never makes Minerva deaf.
///
/// Frames below the floor + margin are smoothly attenuated to silence after a short [hangoverFrames]
/// hold (with hysteresis: [openRatio] to open, [closeRatio] to stay open) so steady background noise
/// does not keep Silero VAD open after the user stops talking, while preserving soft word endings.
class NoiseFloorGate {
  NoiseFloorGate({
    this.minFloor = 0.0015,
    this.maxFloor = 0.035,
    this.openRatio = 2.2,
    this.closeRatio = 1.45,
    this.minOpenMargin = 0.0035,
    this.minCloseMargin = 0.0018,
    this.upAlpha = 0.08,
    this.downAlpha = 0.12,
    this.windowFrames = 48,
    this.minCalibrationFrames = 16,
    this.percentile = 0.20,
    this.hangoverFrames = 4,
    double? initialFloor,
  })  : assert(minFloor > 0 && minFloor < maxFloor),
        assert(closeRatio >= 1.0 && closeRatio < openRatio),
        assert(minCloseMargin >= 0 && minCloseMargin < minOpenMargin),
        assert(windowFrames >= 4),
        assert(minCalibrationFrames >= 1 && minCalibrationFrames <= windowFrames),
        assert(percentile >= 0.0 && percentile <= 0.5),
        assert(hangoverFrames >= 0),
        _floor = (initialFloor ?? minFloor).clamp(minFloor, maxFloor),
        _window = Float64List(windowFrames);

  final double minFloor;
  final double maxFloor;
  final double openRatio;
  final double closeRatio;
  final double minOpenMargin;
  final double minCloseMargin;
  final double upAlpha;
  final double downAlpha;
  final int windowFrames;
  final int minCalibrationFrames;
  final double percentile;
  final int hangoverFrames;

  final Float64List _window;
  int _windowCount = 0;
  int _windowCursor = 0;

  double _floor;
  bool _open = false;
  int _hangover = 0;
  double _gain = 0.0;

  /// Current estimated ambient background RMS floor (clamped to [[minFloor], [maxFloor]]).
  double get floor => _floor;

  /// RMS threshold required to open the gate from closed state.
  double get openThreshold => max(_floor * openRatio, _floor + minOpenMargin);

  /// RMS threshold required to keep the gate open once already open (hysteresis).
  double get closeThreshold => max(_floor * closeRatio, _floor + minCloseMargin);

  /// Whether the gate is currently open (passing audio to VAD at full gain).
  bool get isOpen => _open;

  /// Current output gain in `[0.0, 1.0]`.
  double get gain => _gain;

  /// Computes the root-mean-square amplitude of [samples].
  static double rmsOf(Float32List samples) {
    if (samples.isEmpty) return 0.0;
    var sum = 0.0;
    for (var i = 0; i < samples.length; i++) {
      final v = samples[i];
      sum += v * v;
    }
    return sqrt(sum / samples.length);
  }

  /// Processes one raw audio frame (typically 512 samples = 32 ms at 16 kHz) and returns the frame
  /// to feed to Silero VAD.
  ///
  /// Pass [speechActive] from `vad.isDetected()` so active speech frames never shift the ambient
  /// noise floor estimate.
  Float32List process(Float32List frame, {bool speechActive = false}) {
    if (frame.isEmpty) return frame;
    final rms = rmsOf(frame);
    if (!speechActive) _updateFloor(rms);

    if (rms >= openThreshold) {
      _open = true;
      _hangover = hangoverFrames;
    } else if (_open) {
      if (rms >= closeThreshold) {
        _hangover = hangoverFrames;
      } else if (_hangover > 0) {
        _hangover--;
      } else {
        _open = false;
      }
    }

    final prevGain = _gain;
    if (_open) {
      _gain = 1.0;
    } else if (_gain > 0.0) {
      // Smooth ~2-frame fade to zero so closing the gate never injects a step click into VAD.
      _gain = _gain * 0.25;
      if (_gain < 0.05) _gain = 0.0;
    }

    if (prevGain == 1.0 && _gain == 1.0) return frame;
    if (prevGain == 0.0 && _gain == 0.0) return _zerosFor(frame.length);

    final out = Float32List(frame.length);
    final n = frame.length;
    if (n == 1) {
      out[0] = frame[0] * _gain;
      return out;
    }
    final step = (_gain - prevGain) / (n - 1);
    for (var i = 0; i < n; i++) {
      out[i] = frame[i] * (prevGain + step * i);
    }
    return out;
  }

  /// Resets the open/hangover/gain state (e.g. after VAD reset/flush) while preserving the
  /// calibrated ambient noise floor.
  void resetGate() {
    _open = false;
    _hangover = 0;
    _gain = 0.0;
  }

  /// Resets both gate state and calibrated noise floor back to initial defaults.
  void resetAll() {
    resetGate();
    _floor = minFloor;
    _windowCount = 0;
    _windowCursor = 0;
  }

  void _updateFloor(double rms) {
    final clamped = rms.clamp(minFloor, maxFloor);
    _window[_windowCursor] = clamped;
    _windowCursor = (_windowCursor + 1) % windowFrames;
    if (_windowCount < windowFrames) _windowCount++;

    if (clamped < _floor) {
      // Room got quieter: track down promptly so soft speech is never missed.
      _floor = (_floor + downAlpha * (clamped - _floor)).clamp(minFloor, maxFloor);
      return;
    }

    if (_windowCount >= minCalibrationFrames) {
      final target = _windowPercentile();
      if (target > _floor) {
        _floor = (_floor + upAlpha * (target - _floor)).clamp(minFloor, maxFloor);
      }
    }
  }

  double _windowPercentile() {
    final copy = List<double>.generate(_windowCount, (i) => _window[i], growable: false)..sort();
    final idx = min(copy.length - 1, (percentile * (copy.length - 1)).floor());
    return copy[idx];
  }

  Float32List? _cachedZeros;

  Float32List _zerosFor(int length) {
    final z = _cachedZeros;
    if (z != null && z.length == length) return z;
    final created = Float32List(length);
    _cachedZeros = created;
    return created;
  }
}
