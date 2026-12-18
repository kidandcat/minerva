import 'dart:async';
import 'dart:math' show Random, max;

import 'package:flutter/foundation.dart';

import '../audio/native_audio.dart';
import '../voice/noise_floor.dart';
import '../voice/speech_hold.dart';

/// Minimal audio engine contract shared by [NativeAudio] and test fakes behind [AudioFloor].
abstract interface class AudioFloorBackend {
  Stream<Float32List> get mic;
  Stream<(Float32List, int)> get output;
  Stream<void> get idle;
  Stream<(bool, bool)> get interruptions;
  bool get isPlaying;
  bool get isPaused;
  bool get running;
  bool get interrupted;
  Future<String> start({required int playRate});
  Future<void> setMicMuted(bool muted);
  Future<void> play(Float32List samples);
  Future<void> pause();
  Future<void> resume();
  Future<void> stop();
  Future<void> shutdown();
}

class _FloorParticipant {
  _FloorParticipant({
    required this.onMic,
    required this.onOutput,
    required this.onIdle,
    this.onError,
    this.onMuteMic,
  });

  final void Function(Float32List samples) onMic;
  final void Function(Float32List samples, int sampleRate) onOutput;
  final VoidCallback onIdle;
  final void Function(String? error)? onError;
  final VoidCallback? onMuteMic;
  bool listening = false;
}

/// Arbitrates the phone's single loudspeaker and microphone across 1..N connected [RemoteAssistant]s:
///
/// 1. **No simultaneous speech (FIFO speaker floor)**: only one host plays through the speaker at a
///    time ([activeSpeaker]). Voice frames from other hosts are buffered per host and queued in
///    FIFO order ([queuedSpeakers]) until the current speaker finishes (`idle`), then the next host
///    takes the floor and plays its buffered frames.
/// 2. **No cross-talk**: while a host actively holds the speaker floor (and the user is not
///    speaking), microphone audio is routed only to that speaking host (so the user can still
///    barge-in using the phone's echo canceller) and withheld from all other hosts — plus an
///    optional brief [postSpeechGuard] tail after the speaker finishes — while buffering the last
///    [preRollDuration] of echo-cancelled mic frames.
/// 3. **User-voice priority**: in multi-Minerva mode, as soon as the user starts speaking over an
///    active Minerva (detected locally on the echo-cancelled mic via sustained post-AEC energy, or
///    confirmed by the speaking desktop's `pause` / `stop(bargeIn: true)`), the speaking Minerva is
///    paused/silenced at once, the buffered [preRollDuration] is flushed to the other Minervas so
///    they hear the complete phrase from the first word, and interrupted/queued Minervas stay
///    silent for at least [userHoldDuration] (4.5 s) after the user stops speaking (while an
///    unheld Minerva answering the user can speak right away once the user finishes).
/// 4. **Per-host presence & idle**: playback output samples animate ONLY the active speaker's orb,
///    and `idle` is delivered ONLY to the host whose playback actually finished (or was stopped).
class AudioFloor extends ChangeNotifier {
  AudioFloor({
    AudioFloorBackend? backend,
    this.postSpeechGuard = const Duration(milliseconds: 250),
    this.preRollDuration = const Duration(milliseconds: 450),
    Duration? userHoldDuration,
    this.userHoldMin = SpeechHold.defaultMinBackoff,
    this.userHoldMax = SpeechHold.defaultMaxBackoff,
    this.random,
    this.userVoiceOnset = const Duration(milliseconds: 96),
    this.userVoiceEndSilence = const Duration(milliseconds: 400),
    this.userVoiceThreshold = 0.03,
    this.micSampleRate = 16000,
  })  : backend = backend ?? NativeAudio(),
        _fixedUserHoldDuration = userHoldDuration {
    _interrupted = this.backend.interrupted;
    _subs
      ..add(this.backend.mic.listen(_onMic))
      ..add(this.backend.output.listen(_onOutput))
      ..add(this.backend.idle.listen((_) => _onBackendIdle()))
      ..add(this.backend.interruptions.listen(_onBackendInterruption));
  }

  final AudioFloorBackend backend;

  /// How long after a speaker finishes (when no other speaker is queued) mic audio stays held from
  /// the OTHER hosts so loudspeaker reverberation decays cleanly.
  final Duration postSpeechGuard;

  /// How much echo-cancelled mic audio captured while another Minerva was speaking is kept in a
  /// rolling buffer and flushed to peers as soon as the user interrupts.
  final Duration preRollDuration;

  /// Randomized CSMA/CD hold bounds (3–6 s by default) after the user stops speaking before an
  /// interrupted or queued Minerva may resume speaking, preventing multiple Minervas from
  /// synchronizing and interrupting each other.
  final Duration userHoldMin;
  final Duration userHoldMax;
  final Duration? _fixedUserHoldDuration;
  final Random? random;
  Duration? _lastUserHoldDuration;

  /// Fixed override when supplied (tests), else null (randomized in `[userHoldMin, userHoldMax]`).
  Duration? get fixedUserHoldDuration => _fixedUserHoldDuration;

  /// Last hold duration sampled by [_onUserSpeechEnded], for diagnostics and tests.
  Duration? get lastUserHoldDuration => _lastUserHoldDuration;

  /// Samples the next post-interruption hold duration: fixed override if configured, else
  /// uniformly random in `[userHoldMin, userHoldMax]`.
  Duration nextUserHoldDuration() =>
      _fixedUserHoldDuration ??
      SpeechHold.randomBackoff(min: userHoldMin, max: userHoldMax, random: random);

  /// Sustained post-AEC voice duration required to confirm user speech locally on the phone
  /// (prevents brief residual echo clicks from unblocking peers).
  final Duration userVoiceOnset;

  /// Silence after the last detected user voice frame before ending [userSpeaking] and starting
  /// the [userHoldDuration] cooldown.
  final Duration userVoiceEndSilence;

  /// Minimum post-AEC frame RMS to count as user speech over a speaking Minerva (combined with the
  /// adaptive [NoiseFloorGate] threshold).
  final double userVoiceThreshold;

  /// Sample rate of the phone's microphone stream (Hz).
  final int micSampleRate;

  final _subs = <StreamSubscription<Object?>>[];
  final _participants = <String, _FloorParticipant>{};
  final _rates = <String, int>{};
  final _pending = <String, List<Float32List>>{};
  final _queue = <String>[];
  final _pausedQueued = <String>{};
  final _yieldedPaused = <String>{};

  final _noiseGate = NoiseFloorGate();
  final _micPreRoll = <Float32List>[];
  int _micPreRollSamples = 0;
  int _onsetSamples = 0;
  bool _userSpeaking = false;
  Timer? _userSilenceTimer;
  Timer? _userHoldTimer;
  final _heldSpeakers = <String>{};

  String? _speaker;
  bool _desktopPaused = false;
  bool _floorPaused = false;
  bool _yieldingSpeaker = false;
  int? _activeRate;
  Future<void>? _starting;
  int _turnGen = 0;

  /// The host that just finished speaking during [postSpeechGuard], so only it keeps receiving mic
  /// while the tail guard suppresses mic to the other hosts.
  String? _tailSpeaker;
  Timer? _tailTimer;
  bool _disposed = false;
  bool _interrupted = false;
  bool _hasListeningState = false;
  bool? _lastBackendMicMuted;

  bool get _speakerPaused => _desktopPaused || _floorPaused;

  int get _preRollMaxSamples => (preRollDuration.inMicroseconds * micSampleRate / 1000000).round();
  int get _onsetTargetSamples => (userVoiceOnset.inMicroseconds * micSampleRate / 1000000).round();

  /// The host currently actively shielding peers from mic audio, or null when all hosts listen.
  String? get _shieldingHost {
    if (_userSpeaking) return null;
    if (_speaker != null && !_speakerPaused) return _speaker;
    return _tailSpeaker;
  }

  /// The host currently owning the phone's loudspeaker (playing or paused), or null when silent.
  String? get activeSpeaker => _speaker;

  /// Hosts currently waiting in FIFO order for their turn to speak.
  List<String> get queuedSpeakers => List.unmodifiable(_queue);

  /// Whether the user is currently speaking with priority over all Minervas.
  bool get userSpeaking => _userSpeaking;

  /// Whether interrupted/queued Minervas are currently held in the post-speech silence window.
  bool get isUserHolding => _userHoldTimer != null;

  /// Whether [id] is actively playing audio on the loudspeaker (false while paused).
  bool isSpeaking(String id) => _speaker == id && !_speakerPaused;

  /// Whether [id]'s playback is currently paused (by its desktop or by user-voice priority).
  bool isPaused(String id) =>
      (_speaker == id && _speakerPaused) || _pausedQueued.contains(id) || _yieldedPaused.contains(id);

  /// Whether [id] has voice audio buffered waiting for the speaker floor.
  bool isQueued(String id) => _queue.contains(id);

  /// Whether another Minerva is currently actively speaking (or in its post-speech acoustic guard
  /// tail), meaning [id] must not receive mic audio or pulse from another Minerva's voice.
  bool isPeerSpeakingFor(String id) {
    final host = _shieldingHost;
    return host != null && host != id;
  }

  /// Whether the underlying native audio engine is currently suspended by a system interruption
  /// (e.g. an incoming cellular or VoIP call).
  bool get isInterrupted => _interrupted;

  /// Number of registered hosts currently ready and unmuted (0 or 1 under exclusive mic ownership).
  int get listeningCount => _participants.values.where((p) => p.listening).length;

  /// The single host currently owning the phone microphone (unmuted and ready), or `null`.
  String? get activeListener {
    for (final entry in _participants.entries) {
      if (entry.value.listening) return entry.key;
    }
    return null;
  }

  /// Registers a host participant so it receives mic, output, idle and exclusive-mute callbacks.
  void register(
    String id, {
    required void Function(Float32List samples) onMic,
    required void Function(Float32List samples, int sampleRate) onOutput,
    required VoidCallback onIdle,
    void Function(String? error)? onError,
    VoidCallback? onMuteMic,
  }) {
    _participants[id] = _FloorParticipant(
      onMic: onMic,
      onOutput: onOutput,
      onIdle: onIdle,
      onError: onError,
      onMuteMic: onMuteMic,
    );
  }

  /// Updates whether [id] is ready and unmuted (actively listening to the phone mic), enforcing
  /// exclusive microphone ownership so at most one Minerva is unmuted at a time:
  ///
  /// - When [claimExclusive] is true (explicit user action on the phone, e.g. tapping a Minerva to
  ///   unmute it), [id] becomes the sole active listener and every other listening host is muted
  ///   via its `onMuteMic` callback.
  /// - When [claimExclusive] is false (passive connection or desktop-pushed state while another
  ///   Minerva is already listening), [id] yields to the existing active listener and is muted via
  ///   its own `onMuteMic` callback.
  void setListening(String id, bool listening, {bool claimExclusive = false}) {
    final p = _participants[id];
    if (p == null) return;
    _hasListeningState = true;
    if (!listening) {
      p.listening = false;
      _syncBackendMicMute();
      return;
    }

    if (claimExclusive) {
      p.listening = true;
      final toMute = <VoidCallback>[];
      for (final entry in _participants.entries) {
        if (entry.key == id || !entry.value.listening) continue;
        entry.value.listening = false;
        final cb = entry.value.onMuteMic;
        if (cb != null) toMute.add(cb);
      }
      for (final cb in toMute) {
        cb();
      }
      _syncBackendMicMute();
      return;
    }

    final otherListening = _participants.entries.any((e) => e.key != id && e.value.listening);
    if (otherListening) {
      p.listening = false;
      p.onMuteMic?.call();
      _syncBackendMicMute();
      return;
    }
    p.listening = true;
    _syncBackendMicMute();
  }

  void _syncBackendMicMute({bool force = false}) {
    if (_disposed || !_hasListeningState || !backend.running) return;
    final shouldMute = listeningCount == 0;
    if (!force && _lastBackendMicMuted == shouldMute) return;
    _lastBackendMicMuted = shouldMute;
    unawaited(backend.setMicMuted(shouldMute));
  }

  /// Unregisters a host participant (e.g. removed or disposed), releasing the floor if it held it.
  void unregister(String id) {
    _participants.remove(id);
    _syncBackendMicMute();
    _rates.remove(id);
    _pending.remove(id);
    _queue.remove(id);
    _pausedQueued.remove(id);
    _yieldedPaused.remove(id);
    _heldSpeakers.remove(id);
    if (_heldSpeakers.isEmpty && _userHoldTimer != null) {
      _userHoldTimer?.cancel();
      _userHoldTimer = null;
    }
    if (_tailSpeaker == id) {
      _tailTimer?.cancel();
      _tailTimer = null;
      _tailSpeaker = null;
      _clearPreRoll();
      _onsetSamples = 0;
    }
    if (_speaker == id) {
      _turnGen++;
      _desktopPaused = false;
      _floorPaused = false;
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
      _syncBackendMicMute(force: true);
      if (!_disposed) notifyListeners();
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
    if (_interrupted) {
      scheduleMicrotask(() {
        if (!_disposed) _participants[id]?.onIdle();
      });
      return;
    }

    // While the user is actively speaking or this host is held after an interruption, buffer
    // without starting playback.
    if (_userSpeaking || _isHeld(id)) {
      (_pending[id] ??= <Float32List>[]).add(samples);
      if (_speaker != id) {
        if (!_queue.contains(id)) _queue.add(id);
        notifyListeners();
      }
      return;
    }

    if (_yieldingSpeaker) {
      (_pending[id] ??= <Float32List>[]).add(samples);
      if (!_queue.contains(id)) _queue.add(id);
      notifyListeners();
      return;
    }

    if (_speaker == null) {
      _claimFloor(id, initialChunk: samples);
      return;
    }

    if (_speaker == id) {
      if (_speakerPaused || _starting != null || (_pending[id]?.isNotEmpty ?? false)) {
        (_pending[id] ??= <Float32List>[]).add(samples);
      } else {
        unawaited(backend.play(samples));
      }
      return;
    }

    // If the active speaker is paused (e.g. interrupted by the user and waiting out its hold),
    // yield the loudspeaker so an unheld Minerva answering the user can speak right away.
    if (_speakerPaused) {
      _yieldPausedSpeakerFor(id, samples);
      return;
    }

    // Another Minerva is actively speaking: buffer in FIFO order without interrupting it.
    (_pending[id] ??= <Float32List>[]).add(samples);
    if (!_queue.contains(id)) _queue.add(id);
    notifyListeners();
  }

  void _claimFloor(String id, {Float32List? initialChunk}) {
    _tailTimer?.cancel();
    _tailTimer = null;
    _tailSpeaker = null;
    _clearPreRoll();
    _onsetSamples = 0;
    _speaker = id;
    _desktopPaused = false;
    _floorPaused = false;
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
    if (_speakerPaused || _userSpeaking || _isHeld(id)) return;
    final chunks = _pending.remove(id);
    if (chunks == null || chunks.isEmpty) return;
    for (final c in chunks) {
      if (_disposed || _turnGen != gen || _speaker != id || _speakerPaused) return;
      unawaited(backend.play(c));
    }
  }

  void _yieldPausedSpeakerFor(String nextId, Float32List initialChunk) {
    final prev = _speaker!;
    (_pending[nextId] ??= <Float32List>[]).add(initialChunk);
    _queue.remove(nextId);
    _queue.insert(0, nextId);
    if (_desktopPaused) _pausedQueued.add(prev);
    _yieldedPaused.add(prev);
    if (_pending[prev]?.isNotEmpty ?? false) {
      if (!_queue.contains(prev)) _queue.add(prev);
    }
    _turnGen++;
    _speaker = null;
    _desktopPaused = false;
    _floorPaused = false;
    _yieldingSpeaker = true;
    notifyListeners();
    unawaited(_finishYield());
  }

  Future<void> _finishYield() async {
    try {
      await backend.stop();
    } finally {
      _yieldingSpeaker = false;
    }
    if (_disposed) return;
    if (_speaker == null) _advanceQueue();
  }

  /// Pauses [id]'s playback without discarding buffered audio or disturbing another speaker.
  ///
  /// In multi-Minerva mode, pausing the active speaker also grants user-voice priority: buffered
  /// pre-roll mic frames are flushed to peer Minervas and [id] is held for at least
  /// [userHoldDuration] after the user finishes speaking.
  void pause(String id) {
    if (_disposed) return;
    if (_speaker == id) {
      final wasPaused = _speakerPaused;
      _desktopPaused = true;
      if (!wasPaused) unawaited(backend.pause());
      if (_participants.length > 1) {
        _beginUserPriority(
          interruptedSpeaker: id,
          pauseSpeaker: false,
          flushPeersExclude: wasPaused ? null : id,
        );
      } else {
        notifyListeners();
      }
    } else if (_queue.contains(id) || _yieldedPaused.contains(id)) {
      _pausedQueued.add(id);
    }
  }

  /// Resumes [id]'s paused playback (deferred while user-voice priority holds [id]).
  void resume(String id) {
    if (_disposed) return;
    if (_speaker == id) {
      final wasPaused = _speakerPaused;
      _desktopPaused = false;
      if (!_floorPaused) {
        if (wasPaused) unawaited(backend.resume());
        final queued = _pending.remove(id);
        if (queued != null) {
          for (final c in queued) {
            unawaited(backend.play(c));
          }
        }
      }
      notifyListeners();
      return;
    }
    _pausedQueued.remove(id);
    if (_userSpeaking || _isHeld(id)) {
      notifyListeners();
      return;
    }
    if (_yieldedPaused.remove(id)) {
      final hasPending = _pending[id]?.isNotEmpty ?? false;
      if (hasPending) {
        if (!_queue.contains(id)) _queue.add(id);
      } else {
        scheduleMicrotask(() {
          if (!_disposed) _participants[id]?.onIdle();
        });
      }
    }
    if (_speaker == null && !_yieldingSpeaker) _advanceQueue();
  }

  /// Stops and drops [id]'s audio. If [id] is speaking, stops playback and hands the floor to the
  /// next queued host (unless user-voice priority is holding it); if [id] is queued, clears its
  /// buffer and reports idle to [id] alone.
  ///
  /// When [bargeIn] is true (stopped because the user started talking), activates user-voice
  /// priority in multi-Minerva mode so peers immediately receive the pre-roll and live mic while
  /// queued Minervas wait out [userHoldDuration].
  void stop(String id, {bool bargeIn = false}) {
    if (_disposed) return;
    _pausedQueued.remove(id);
    _heldSpeakers.remove(id);
    final wasYielded = _yieldedPaused.remove(id);
    if (_speaker == id) {
      _pending.remove(id);
      final wasShielding = !_speakerPaused;
      if (bargeIn && _participants.length > 1) {
        _beginUserPriority(
          interruptedSpeaker: null,
          pauseSpeaker: false,
          flushPeersExclude: wasShielding ? id : null,
        );
      }
      _desktopPaused = false;
      _floorPaused = false;
      // Leave _speaker set so _onBackendIdle attributes the resulting idle to `id` and advances.
      unawaited(backend.stop());
      return;
    }
    final hadQueued = _queue.remove(id) | (_pending.remove(id)?.isNotEmpty ?? false) | wasYielded;
    if (hadQueued) {
      notifyListeners();
      scheduleMicrotask(() {
        if (!_disposed) _participants[id]?.onIdle();
      });
    }
  }

  void _onMic(Float32List samples) {
    if (_disposed) return;
    final multi = _participants.length > 1;
    final shieldedBy = _shieldingHost;

    // Calibrate the ambient noise floor only when no Minerva is actively playing on the speaker.
    if (shieldedBy == null) {
      _noiseGate.process(samples, speechActive: _userSpeaking);
    }

    final rms = NoiseFloorGate.rmsOf(samples);
    final openThresh = max(userVoiceThreshold, _noiseGate.openThreshold);
    final closeThresh = max(userVoiceThreshold * 0.6, _noiseGate.closeThreshold);

    if (multi && shieldedBy != null) {
      if (rms >= openThresh) {
        _onsetSamples += samples.length;
      } else if (_onsetSamples > 0 && rms < closeThresh) {
        _onsetSamples = 0;
      }

      if (_onsetSamples >= _onsetTargetSamples) {
        _beginUserPriority(
          interruptedSpeaker: _speaker,
          pauseSpeaker: _speaker != null,
          flushPeersExclude: shieldedBy,
        );
        for (final p in _participants.values) {
          p.onMic(samples);
        }
        return;
      }

      _appendPreRoll(samples);
      _participants[shieldedBy]?.onMic(samples);
      return;
    }

    if (shieldedBy != null) {
      // Single-host mode (or tail guard with 1 host): route directly to the host.
      _participants[shieldedBy]?.onMic(samples);
      return;
    }

    // Pre-check incoming voice even while no Minerva is speaking so a host about to start
    // playback waits instead of talking over someone for an instant and getting cut off.
    final voiceNow = _userSpeaking ? rms >= closeThresh : rms >= openThresh;
    if (_userSpeaking) {
      if (voiceNow) _armUserSilenceTimer();
    } else if (_userHoldTimer != null && voiceNow) {
      _onsetSamples = 0;
      _userHoldTimer?.cancel();
      _userHoldTimer = null;
      _userSpeaking = true;
      _armUserSilenceTimer();
      notifyListeners();
    } else if (voiceNow) {
      _onsetSamples += samples.length;
      if (_onsetSamples >= _onsetTargetSamples) {
        _onsetSamples = 0;
        _userSpeaking = true;
        _armUserSilenceTimer();
        notifyListeners();
      }
    } else if (_onsetSamples > 0 && rms < closeThresh) {
      _onsetSamples = 0;
    }

    for (final p in _participants.values) {
      p.onMic(samples);
    }
  }

  void _beginUserPriority({
    required String? interruptedSpeaker,
    required bool pauseSpeaker,
    required String? flushPeersExclude,
  }) {
    _tailTimer?.cancel();
    _tailTimer = null;
    _tailSpeaker = null;
    _userHoldTimer?.cancel();
    _userHoldTimer = null;
    _onsetSamples = 0;
    _userSpeaking = true;

    if (interruptedSpeaker != null) _heldSpeakers.add(interruptedSpeaker);
    _heldSpeakers.addAll(_queue);

    if (_speaker != null && (pauseSpeaker || interruptedSpeaker == _speaker)) {
      final wasPaused = _speakerPaused;
      _floorPaused = true;
      if (pauseSpeaker && !wasPaused) unawaited(backend.pause());
    }

    // Notify listeners before flushing pre-roll so RemoteAssistant.isPeerSpeaking is already false.
    notifyListeners();
    if (flushPeersExclude != null) _flushPreRoll(flushPeersExclude);
    _armUserSilenceTimer();
  }

  void _armUserSilenceTimer() {
    _userSilenceTimer?.cancel();
    _userSilenceTimer = Timer(userVoiceEndSilence, _onUserSpeechEnded);
  }

  void _onUserSpeechEnded() {
    _userSilenceTimer = null;
    if (_disposed || !_userSpeaking) return;
    _userSpeaking = false;

    if (_heldSpeakers.isNotEmpty) {
      final hold = _lastUserHoldDuration = nextUserHoldDuration();
      if (hold > Duration.zero) {
        _userHoldTimer?.cancel();
        _userHoldTimer = Timer(hold, _onUserHoldExpired);
      } else {
        _onUserHoldExpired();
        return;
      }
    }

    notifyListeners();

    // Any unheld responder (e.g. another Minerva answering the user) that queued while the user
    // was still talking can take the floor immediately now that the user stopped speaking.
    if (!_yieldingSpeaker) {
      if (_speaker == null) {
        _advanceQueue();
      } else if (_speakerPaused) {
        final next = _firstEligibleQueued();
        if (next != null) {
          final chunks = _pending.remove(next)!;
          _queue.remove(next);
          final first = chunks.removeAt(0);
          if (chunks.isNotEmpty) _pending[next] = chunks;
          _yieldPausedSpeakerFor(next, first);
        }
      }
    }
  }

  void _onUserHoldExpired() {
    _userHoldTimer = null;
    if (_disposed || _userSpeaking) return;
    _heldSpeakers.clear();

    final readyYielded = [for (final id in _yieldedPaused) if (!_pausedQueued.contains(id)) id];
    for (final id in readyYielded) {
      _yieldedPaused.remove(id);
      final hasPending = _pending[id]?.isNotEmpty ?? false;
      if (hasPending) {
        if (!_queue.contains(id)) _queue.add(id);
      } else {
        scheduleMicrotask(() {
          if (!_disposed) _participants[id]?.onIdle();
        });
      }
    }

    if (_speaker != null && _floorPaused) {
      final wasPaused = _speakerPaused;
      _floorPaused = false;
      if (!_desktopPaused) {
        if (wasPaused) unawaited(backend.resume());
        final queued = _pending.remove(_speaker!);
        if (queued != null) {
          for (final c in queued) {
            unawaited(backend.play(c));
          }
        }
      }
      notifyListeners();
      return;
    }

    if (_speaker == null && !_yieldingSpeaker) {
      if (!_advanceQueue()) notifyListeners();
    } else {
      notifyListeners();
    }
  }

  void _appendPreRoll(Float32List samples) {
    final maxSamples = _preRollMaxSamples;
    if (maxSamples <= 0 || samples.isEmpty) return;
    _micPreRoll.add(samples);
    _micPreRollSamples += samples.length;
    while (_micPreRoll.length > 1 && _micPreRollSamples - _micPreRoll.first.length >= maxSamples) {
      _micPreRollSamples -= _micPreRoll.removeAt(0).length;
    }
  }

  void _clearPreRoll() {
    _micPreRoll.clear();
    _micPreRollSamples = 0;
  }

  void _flushPreRoll(String excludeId) {
    if (_micPreRoll.isEmpty) return;
    final buffered = List<Float32List>.of(_micPreRoll);
    _clearPreRoll();
    for (final entry in _participants.entries) {
      if (entry.key == excludeId) continue;
      for (final chunk in buffered) {
        entry.value.onMic(chunk);
      }
    }
  }

  void _onOutput((Float32List, int) out) {
    if (_disposed || _speaker == null || _speakerPaused) return;
    _participants[_speaker]?.onOutput(out.$1, out.$2);
  }

  void _onBackendInterruption((bool, bool) event) {
    if (_disposed) return;
    final (active, permanent) = event;
    _interrupted = active;
    if (active) {
      _tailTimer?.cancel();
      _tailTimer = null;
      _tailSpeaker = null;
      _userSilenceTimer?.cancel();
      _userSilenceTimer = null;
      _userHoldTimer?.cancel();
      _userHoldTimer = null;
      _userSpeaking = false;
      _onsetSamples = 0;
      _clearPreRoll();

      final toIdle = <String>{
        ?_speaker,
        ..._queue,
        ..._pending.keys,
        ..._yieldedPaused,
      };
      _turnGen++;
      _speaker = null;
      _desktopPaused = false;
      _floorPaused = false;
      _yieldingSpeaker = false;
      _pending.clear();
      _queue.clear();
      _pausedQueued.clear();
      _yieldedPaused.clear();
      _heldSpeakers.clear();
      for (final id in toIdle) {
        _participants[id]?.onIdle();
      }

      if (permanent) {
        final toMute = <VoidCallback>[];
        for (final p in _participants.values) {
          if (!p.listening) continue;
          p.listening = false;
          final cb = p.onMuteMic;
          if (cb != null) toMute.add(cb);
        }
        for (final cb in toMute) {
          cb();
        }
        _syncBackendMicMute();
      }
    }
    notifyListeners();
  }

  void _onBackendIdle() {
    if (_disposed) return;
    final finished = _speaker;
    if (finished == null) return;
    _turnGen++;
    _speaker = null;
    _desktopPaused = false;
    _floorPaused = false;
    _participants[finished]?.onIdle();
    if (!_advanceQueue()) {
      if (!_userSpeaking && postSpeechGuard > Duration.zero && _participants.length > 1) {
        _clearPreRoll();
        _onsetSamples = 0;
        _tailSpeaker = finished;
        _tailTimer?.cancel();
        _tailTimer = Timer(postSpeechGuard, () {
          if (_disposed) return;
          _tailSpeaker = null;
          _tailTimer = null;
          _clearPreRoll();
          _onsetSamples = 0;
          notifyListeners();
        });
      } else {
        _clearPreRoll();
        _onsetSamples = 0;
      }
      notifyListeners();
    }
  }

  bool _isHeld(String id) => _heldSpeakers.contains(id) && (_userSpeaking || _userHoldTimer != null);

  String? _firstEligibleQueued() {
    if (_userSpeaking) return null;
    for (final id in _queue) {
      if (!_pausedQueued.contains(id) && !_isHeld(id)) return id;
    }
    return null;
  }

  /// Promotes the first non-paused, non-held queued host to the speaker floor; returns true if one
  /// claimed it.
  bool _advanceQueue() {
    if (_userSpeaking || _yieldingSpeaker) return false;
    while (_queue.isNotEmpty) {
      final idx = _queue.indexWhere((id) => !_pausedQueued.contains(id) && !_isHeld(id));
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

  /// Releases the underlying native audio engine (microphone + speaker) and clears floor state
  /// without disposing registered participants, so [ensureStarted] can restart cleanly later.
  Future<void> shutdown() async {
    if (_disposed) return;
    _tailTimer?.cancel();
    _tailTimer = null;
    _tailSpeaker = null;
    _userSilenceTimer?.cancel();
    _userSilenceTimer = null;
    _userHoldTimer?.cancel();
    _userHoldTimer = null;
    _turnGen++;
    _speaker = null;
    _desktopPaused = false;
    _floorPaused = false;
    _yieldingSpeaker = false;
    _userSpeaking = false;
    _onsetSamples = 0;
    _activeRate = null;
    _interrupted = false;
    _lastBackendMicMuted = null;
    _pending.clear();
    _queue.clear();
    _pausedQueued.clear();
    _yieldedPaused.clear();
    _heldSpeakers.clear();
    _clearPreRoll();
    try {
      await backend.shutdown();
    } catch (e) {
      debugPrint('remote audio shutdown failed: $e');
    }
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _tailTimer?.cancel();
    _tailTimer = null;
    _userSilenceTimer?.cancel();
    _userSilenceTimer = null;
    _userHoldTimer?.cancel();
    _userHoldTimer = null;
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    _participants.clear();
    _pending.clear();
    _queue.clear();
    _pausedQueued.clear();
    _yieldedPaused.clear();
    _heldSpeakers.clear();
    _clearPreRoll();
    _speaker = null;
    unawaited(backend.stop());
    super.dispose();
  }
}
