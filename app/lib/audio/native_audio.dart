import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Dart side of the native voice-processing audio engine (macos/Runner/MainFlutterWindow.swift).
///
/// One engine does echo-cancelled capture and playback, so the user can talk over the assistant.
///
/// [isPlaying] keeps Minerva "speaking" (and her queue of messages waiting) until the engine says
/// it is idle. Should that never come (the engine stopped under what was queued), it is taken as
/// idle [idleGrace] after what was queued should have finished playing.
class NativeAudio {
  NativeAudio({this.idleGrace = const Duration(seconds: 5)});

  final Duration idleGrace;

  static const _methods = MethodChannel('minerva/audio');
  static const _events = EventChannel('minerva/audio_events');

  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  StreamSubscription<dynamic>? _sub;
  bool _playing = false;
  bool _running = false;
  bool _micMuted = false;
  int _playRate = 44100;

  /// When what was queued should have finished playing, and the check after it.
  DateTime _playsUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _watchdog;

  /// Echo-cancelled mic audio, 16 kHz mono.
  Stream<Float32List> get mic => _mic.stream;

  /// Audio being played right now (samples, sample rate), for the presence animation.
  Stream<(Float32List, int)> get output => _out.stream;

  /// Fires when the playback queue drains (or after [stop]).
  Stream<void> get idle => _idle.stream;

  bool get isPlaying => _playing;

  /// The engine is on: the Mac's mic is open and its speaker plays.
  bool get running => _running;

  /// Only the microphone input is muted (speaker playback keeps running).
  bool get micMuted => _micMuted;

  Future<String> start({required int playRate}) async {
    _sub ??= _events.receiveBroadcastStream().listen((e) {
      final m = e as Map;
      switch (m['t']) {
        case 'mic':
          if (!_micMuted) _mic.add(m['d'] as Float32List);
        case 'out':
          _out.add((m['d'] as Float32List, m['sr'] as int));
        case 'idle':
          _playing = false;
          _watchdog?.cancel();
          _idle.add(null);
      }
    });
    _playRate = playRate;
    final format = (await _methods.invokeMethod<String>('start', {'playRate': playRate}))!;
    _running = true;
    return format;
  }

  /// Mutes or unmutes only the microphone input while keeping speaker playback running.
  Future<void> setMicMuted(bool muted) async {
    _micMuted = muted;
    try {
      await _methods.invokeMethod('setMicMuted', muted);
    } on MissingPluginException {
      // Tests or platforms without a native mic-mute handler.
    }
  }

  /// Stops the engine and releases the mic (the menu bar mic indicator goes away).
  Future<void> shutdown() async {
    _running = false;
    _playing = false;
    _watchdog?.cancel();
    await _methods.invokeMethod('shutdown');
  }

  /// Plays mono samples; while the engine is off they are dropped (and it reports idle at once).
  Future<void> play(Float32List samples) async {
    if (samples.isEmpty) return;
    if (!_running) {
      scheduleMicrotask(() => _idle.add(null));
      return;
    }
    _playing = true;
    final now = DateTime.now();
    final from = _playsUntil.isAfter(now) ? _playsUntil : now;
    _playsUntil = from.add(Duration(microseconds: samples.length * Duration.microsecondsPerSecond ~/ _playRate));
    _watchdog?.cancel();
    _watchdog = Timer(_playsUntil.difference(now) + idleGrace, _noIdle);
    await _methods.invokeMethod('play', samples);
  }

  /// The engine never said the queue drained: it is idle all the same, and what it may still
  /// hold is dropped.
  void _noIdle() {
    if (!_playing) return;
    debugPrint('audio: no idle from the engine ${idleGrace.inSeconds}s after its voice should have ended; '
        'taking it as idle');
    _playing = false;
    _idle.add(null);
    if (_running) unawaited(_methods.invokeMethod('stop').catchError((Object _) {}));
  }

  Future<void> stop() async {
    _playing = false;
    _watchdog?.cancel();
    _playsUntil = DateTime.fromMillisecondsSinceEpoch(0);
    if (!_running) {
      scheduleMicrotask(() => _idle.add(null));
      return;
    }
    await _methods.invokeMethod('stop');
  }
}
