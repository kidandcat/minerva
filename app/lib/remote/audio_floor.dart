import 'dart:async';

import 'package:flutter/foundation.dart';

import '../audio/native_audio.dart';

/// Minimal audio engine contract shared by [NativeAudio] and test fakes behind [AudioFloor].
abstract interface class AudioFloorBackend {
  Stream<Float32List> get mic;
  Stream<(Float32List, int)> get output;
  Stream<void> get idle;
  bool get isPlaying;
  bool get isPaused;
  bool get running;
  Future<String> start({required int playRate});
  Future<void> play(Float32List samples);
  Future<void> pause();
  Future<void> resume();
  Future<void> stop();
}

class _FloorParticipant {
  _FloorParticipant({
    required this.onMic,
    required this.onOutput,
    required this.onIdle,
    this.onError,
  });

  final void Function(Float32List samples) onMic;
  final void Function(Float32List samples, int sampleRate) onOutput;
  final VoidCallback onIdle;
  final void Function(String? error)? onError;
}

/// Arbitrates the phone's single loudspeaker and microphone across 1..N connected [RemoteAssistant]s:
///
/// 1. **No simultaneous speech (FIFO speaker floor)**: only one host plays through the speaker at a
///    time ([activeSpeaker]). Voice frames from other hosts are buffered per host and queued in
///    FIFO order ([queuedSpeakers]) until the current speaker finishes (`idle`), then the next host
///    takes the floor and plays its buffered frames.
/// 2. **No cross-talk**: while any host holds the speaker floor, microphone audio is routed ONLY to
///    that speaking host (so the user can still barge-in using the phone's echo canceller) and is
///    suppressed for all other hosts — plus an optional brief [postSpeechGuard] tail after the
///    speaker finishes — so one Minerva never hears, transcribes or replies to another.
/// 3. **Per-host presence & idle**: playback output samples animate ONLY the active speaker's orb,
///    and `idle` is delivered ONLY to the host whose playback actually finished (or was stopped).
class AudioFloor extends ChangeNotifier {
  AudioFloor({
    AudioFloorBackend? backend,
    this.postSpeechGuard = const Duration(milliseconds: 250),
  }) : backend = backend ?? NativeAudio() {
    _subs
      ..add(this.backend.mic.listen(_onMic))
      ..add(this.backend.output.listen(_onOutput))
      ..add(this.backend.idle.listen((_) => _onBackendIdle()));
  }

  final AudioFloorBackend backend;

  /// How long after a speaker finishes (when no other speaker is queued) mic audio stays held from
  /// the OTHER hosts so loudspeaker reverberation decays cleanly.
  final Duration postSpeechGuard;

  final _subs = <StreamSubscription<Object?>>[];
  final _participants = <String, _FloorParticipant>{};
  final _rates = <String, int>{};
  final _pending = <String, List<Float32List>>{};
  final _queue = <String>[];
  final _pausedQueued = <String>{};

  String? _speaker;
  bool _speakerPaused = false;
  int? _activeRate;
  Future<void>? _starting;
  int _turnGen = 0;

  /// The host that just finished speaking during [postSpeechGuard], so only it keeps receiving mic
  /// while the tail guard suppresses mic to the other hosts.
  String? _tailSpeaker;
  Timer? _tailTimer;
  bool _disposed = false;

  /// The host currently playing through the phone's loudspeaker, or null when silent.
  String? get activeSpeaker => _speaker;

  /// Hosts currently waiting in FIFO order for their turn to speak.
  List<String> get queuedSpeakers => List.unmodifiable(_queue);

  /// Whether [id] currently holds the speaker floor.
  bool isSpeaking(String id) => _speaker == id;

  /// Whether [id] has voice audio buffered waiting for the speaker floor.
  bool isQueued(String id) => _queue.contains(id);

  /// Whether another Minerva is currently speaking (or in its post-speech acoustic guard tail),
  /// meaning [id] must not receive mic audio or pulse from another Minerva's voice.
  bool isPeerSpeakingFor(String id) {
    if (_speaker != null) return _speaker != id;
    return _tailSpeaker != null && _tailSpeaker != id;
  }

  /// Registers a host participant so it receives mic, output and idle callbacks.
  void register(
    String id, {
    required void Function(Float32List samples) onMic,
    required void Function(Float32List samples, int sampleRate) onOutput,
    required VoidCallback onIdle,
    void Function(String? error)? onError,
  }) {
    _participants[id] = _FloorParticipant(
      onMic: onMic,
      onOutput: onOutput,
      onIdle: onIdle,
      onError: onError,
    );
  }

  /// Unregisters a host participant (e.g. removed or disposed), releasing the floor if it held it.
  void unregister(String id) {
    _participants.remove(id);
    _rates.remove(id);
    _pending.remove(id);
    _queue.remove(id);
    _pausedQueued.remove(id);
    if (_tailSpeaker == id) {
      _tailTimer?.cancel();
      _tailTimer = null;
      _tailSpeaker = null;
    }
    if (_speaker == id) {
      _turnGen++;
      _speakerPaused = false;
      if (backend.isPlaying) {
        // Keep _speaker = id until stop()'s idle fires so _onBackendIdle advances cleanly after stop.
        unawaited(backend.stop());
      } else {
        _speaker = null;
        _advanceQueue();
      }
      notifyListeners();
    }
  }

  /// Records [id]'s playback sample rate and ensures the underlying audio engine is started once.
  Future<void> ensureStarted(String id, int playRate) async {
    _rates[id] = playRate;
    if (_disposed) return;
    if (backend.running && _activeRate != null) return;
    if (_starting != null) {
      await _starting;
      return;
    }
    await _startBackend(playRate, notifyHostId: id);
  }

  Future<void> _startBackend(int rate, {String? notifyHostId}) async {
    final completer = Completer<void>();
    _starting = completer.future;
    try {
      final format = await backend.start(playRate: rate);
      _activeRate = rate;
      if (notifyHostId != null) {
        _participants[notifyHostId]?.onError?.call(null);
      } else {
        for (final p in _participants.values) {
          p.onError?.call(null);
        }
      }
      debugPrint('remote audio: $format');
    } catch (e) {
      debugPrint('remote audio start failed: $e');
      if (notifyHostId != null) {
        _participants[notifyHostId]?.onError?.call('$e');
      } else {
        for (final p in _participants.values) {
          p.onError?.call('$e');
        }
      }
    } finally {
      _starting = null;
      if (!completer.isCompleted) completer.complete();
    }
  }

  /// Queues a voice frame from [id]: plays at once if [id] owns (or acquires) the speaker floor,
  /// else buffers it in FIFO order until earlier speakers finish.
  void enqueueVoice(String id, Float32List samples) {
    if (_disposed || samples.isEmpty || !_participants.containsKey(id)) return;
    if (_speaker == null) {
      _claimFloor(id, initialChunk: samples);
      return;
    }
    if (_speaker == id) {
      if (_starting != null || (_pending[id]?.isNotEmpty ?? false)) {
        (_pending[id] ??= <Float32List>[]).add(samples);
      } else {
        unawaited(backend.play(samples));
      }
      return;
    }
    // Another Minerva is currently speaking: buffer in FIFO order without interrupting it.
    (_pending[id] ??= <Float32List>[]).add(samples);
    if (!_queue.contains(id)) _queue.add(id);
    notifyListeners();
  }

  void _claimFloor(String id, {Float32List? initialChunk}) {
    _tailTimer?.cancel();
    _tailTimer = null;
    _tailSpeaker = null;
    _speaker = id;
    _speakerPaused = false;
    final gen = ++_turnGen;
    final buffered = _pending.remove(id);
    final chunks = <Float32List>[
      ...?buffered,
      ?initialChunk,
    ];
    notifyListeners();
    if (chunks.isEmpty) return;

    final wantedRate = _rates[id];
    final needsRateSwitch = wantedRate != null && (!backend.running || _activeRate != wantedRate);
    if (_starting != null || needsRateSwitch) {
      (_pending[id] ??= <Float32List>[]).addAll(chunks);
      unawaited(_flushAfterStart(id, gen, wantedRate));
      return;
    }
    for (final c in chunks) {
      unawaited(backend.play(c));
    }
  }

  Future<void> _flushAfterStart(String id, int gen, int? wantedRate) async {
    if (_starting != null) await _starting;
    if (_disposed || _turnGen != gen || _speaker != id) return;
    if (wantedRate != null && (!backend.running || _activeRate != wantedRate)) {
      await _startBackend(wantedRate, notifyHostId: id);
    }
    if (_disposed || _turnGen != gen || _speaker != id) return;
    final chunks = _pending.remove(id);
    if (chunks == null || chunks.isEmpty) return;
    for (final c in chunks) {
      if (_disposed || _turnGen != gen || _speaker != id) return;
      unawaited(backend.play(c));
    }
  }

  /// Pauses [id]'s playback without discarding buffered audio or disturbing another speaker.
  void pause(String id) {
    if (_disposed) return;
    if (_speaker == id) {
      _speakerPaused = true;
      unawaited(backend.pause());
      notifyListeners();
    } else if (_queue.contains(id)) {
      _pausedQueued.add(id);
    }
  }

  /// Resumes [id]'s paused playback.
  void resume(String id) {
    if (_disposed) return;
    if (_speaker == id) {
      _speakerPaused = false;
      unawaited(backend.resume());
      notifyListeners();
    } else if (_pausedQueued.remove(id) && _speaker == null) {
      _advanceQueue();
    }
  }

  /// Stops and drops [id]'s audio. If [id] is speaking, stops playback and hands the floor to the
  /// next queued host; if [id] is queued, clears its buffer and reports idle to [id] alone.
  void stop(String id) {
    if (_disposed) return;
    _pausedQueued.remove(id);
    if (_speaker == id) {
      _pending.remove(id);
      _speakerPaused = false;
      // Leave _speaker set so _onBackendIdle attributes the resulting idle to `id` and advances.
      unawaited(backend.stop());
      return;
    }
    final hadQueued = _queue.remove(id) | (_pending.remove(id)?.isNotEmpty ?? false);
    if (hadQueued) {
      notifyListeners();
      scheduleMicrotask(() {
        if (!_disposed) _participants[id]?.onIdle();
      });
    }
  }

  void _onMic(Float32List samples) {
    if (_disposed) return;
    if (_speaker != null) {
      // Only the speaking Minerva receives echo-cancelled mic (for user barge-in);
      // all other Minervas are shielded from hearing the speaker.
      _participants[_speaker]?.onMic(samples);
      return;
    }
    if (_tailSpeaker != null) {
      _participants[_tailSpeaker]?.onMic(samples);
      return;
    }
    for (final p in _participants.values) {
      p.onMic(samples);
    }
  }

  void _onOutput((Float32List, int) out) {
    if (_disposed || _speaker == null || _speakerPaused) return;
    _participants[_speaker]?.onOutput(out.$1, out.$2);
  }

  void _onBackendIdle() {
    if (_disposed) return;
    final finished = _speaker;
    if (finished == null) return;
    _turnGen++;
    _speaker = null;
    _speakerPaused = false;
    _participants[finished]?.onIdle();
    if (!_advanceQueue()) {
      if (postSpeechGuard > Duration.zero && _participants.length > 1) {
        _tailSpeaker = finished;
        _tailTimer?.cancel();
        _tailTimer = Timer(postSpeechGuard, () {
          if (_disposed) return;
          _tailSpeaker = null;
          _tailTimer = null;
          notifyListeners();
        });
      }
      notifyListeners();
    }
  }

  /// Promotes the first non-paused queued host to the speaker floor; returns true if one claimed it.
  bool _advanceQueue() {
    while (_queue.isNotEmpty) {
      final idx = _queue.indexWhere((id) => !_pausedQueued.contains(id));
      if (idx < 0) return false;
      final next = _queue.removeAt(idx);
      final chunks = _pending[next];
      if (!_participants.containsKey(next) || chunks == null || chunks.isEmpty) {
        _pending.remove(next);
        continue;
      }
      _claimFloor(next);
      return true;
    }
    return false;
  }

  @override
  void dispose() {
    _disposed = true;
    _tailTimer?.cancel();
    _tailTimer = null;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _participants.clear();
    _pending.clear();
    _queue.clear();
    _pausedQueued.clear();
    _speaker = null;
    unawaited(backend.stop());
    super.dispose();
  }
}
