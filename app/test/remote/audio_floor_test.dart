import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/remote_assistant.dart';

class _FakeAudioBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();
  final _interruptions = StreamController<(bool, bool)>.broadcast();
  final micMuteCalls = <bool>[];

  final startedRates = <int>[];
  final played = <Float32List>[];
  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopCalls = 0;

  @override
  bool isPlaying = false;
  @override
  bool isPaused = false;
  @override
  bool running = false;

  @override
  Stream<Float32List> get mic => _mic.stream;
  @override
  Stream<(Float32List, int)> get output => _out.stream;
  @override
  bool interrupted = false;
  @override
  Stream<void> get idle => _idle.stream;
  @override
  Stream<(bool, bool)> get interruptions => _interruptions.stream;

  @override
  Future<String> start({required int playRate}) async {
    startedRates.add(playRate);
    running = true;
    return 'fake $playRate Hz';
  }

  @override
  Future<void> setMicMuted(bool muted) async => micMuteCalls.add(muted);
  void emitInterruption(bool active, {bool permanent = false}) {
    interrupted = active;
    if (active) {
      isPlaying = false;
      isPaused = false;
    }
    _interruptions.add((active, permanent));
  }

  @override
  Future<void> play(Float32List samples) async {
    isPlaying = true;
    played.add(samples);
  }

  @override
  Future<void> pause() async {
    isPaused = true;
    pauseCalls++;
  }

  @override
  Future<void> resume() async {
    isPaused = false;
    resumeCalls++;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    final wasPlaying = isPlaying;
    isPlaying = false;
    isPaused = false;
    if (wasPlaying) _idle.add(null);
  }

  void emitMic(Float32List samples) => _mic.add(samples);
  void emitOutput(Float32List samples, int rate) => _out.add((samples, rate));
  void emitIdle() {
    isPlaying = false;
    isPaused = false;
    _idle.add(null);
  }

  @override
  Future<void> shutdown() async {
    running = false;
    isPlaying = false;
    isPaused = false;
  }

  Future<void> close() async {
    await _mic.close();
    await _out.close();
    await _idle.close();
    await _interruptions.close();
  }
}

Float32List _chunk(double tag, [int length = 64]) => Float32List(length)..fillRange(0, length, tag);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('A speaks -> B queues and receives no mic -> A finishes -> B speaks and A receives no mic', () async {
    final backend = _FakeAudioBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    addTearDown(() async {
      floor.dispose();
      await backend.close();
    });

    final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
    final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, floor: floor, hostId: 'b', syncGlobalSettings: false);
    addTearDown(() {
      a.dispose();
      b.dispose();
    });

    final sentA = <Map<String, Object?>>[];
    final sentB = <Map<String, Object?>>[];
    final micA = <Float32List>[];
    final micB = <Float32List>[];
    a
      ..onSendForTest = sentA.add
      ..onSendAudioForTest = (_, s) => micA.add(s);
    b
      ..onSendForTest = sentB.add
      ..onSendAudioForTest = (_, s) => micB.add(s);

    // Both desktops greet with the same sample rate -> underlying engine starts once.
    a.handleMessage({'t': 'hello', 'rate': 24000});
    b.handleMessage({'t': 'hello', 'rate': 24000});
    await pumpEventQueue();
    expect(backend.startedRates, [24000]);
    expect(sentA, isEmpty);
    expect(sentB, [{'t': 'mic_mute', 'on': true}]);
    expect(a.micMuted, isFalse);
    expect(b.micMuted, isTrue);
    sentA.clear();
    sentB.clear();

    // When nobody is speaking, mic reaches both A and B.
    backend.emitMic(_chunk(0.2));
    await pumpEventQueue();
    expect(micA, hasLength(1));
    expect(micB, hasLength(1));
    micA.clear();
    micB.clear();

    // A starts speaking.
    final voiceA = _chunk(0.11);
    a.handleVoiceForTest(voiceA);
    await pumpEventQueue();
    expect(floor.activeSpeaker, 'a');
    expect(a.isSpeaking, isTrue);
    expect(b.isSpeaking, isFalse);
    expect(b.isPeerSpeaking, isTrue);
    expect(backend.played, [voiceA]);

    // Output audio animates ONLY A's orb, never B's.
    backend.emitOutput(_chunk(0.6), 24000);
    await pumpEventQueue();
    expect(a.presence.level, greaterThan(0));
    expect(b.presence.level, 0);

    // While A speaks, mic goes ONLY to A (echo-cancelled barge-in), NEVER to B (no cross-talk).
    backend.emitMic(_chunk(0.4));
    await pumpEventQueue();
    expect(micA, hasLength(1));
    expect(micB, isEmpty);
    expect(b.presence.level, 0);
    micA.clear();

    // While A is still speaking, B sends two voice frames -> buffered in FIFO queue, NOT played yet.
    final voiceB1 = _chunk(0.21);
    final voiceB2 = _chunk(0.22);
    b.handleVoiceForTest(voiceB1);
    b.handleVoiceForTest(voiceB2);
    await pumpEventQueue();
    expect(b.isQueuedToSpeak, isTrue);
    expect(b.isSpeaking, isFalse);
    expect(backend.played, [voiceA]);
    expect(sentB, isEmpty);

    // A finishes speaking -> A receives idle{n: 1}, and B immediately takes the floor and plays its chunks.
    backend.emitIdle();
    await pumpEventQueue();
    expect(sentA, [
      {'t': 'idle', 'n': 1},
    ]);
    expect(floor.activeSpeaker, 'b');
    expect(a.isSpeaking, isFalse);
    expect(a.isPeerSpeaking, isTrue);
    expect(b.isSpeaking, isTrue);
    expect(b.isQueuedToSpeak, isFalse);
    expect(backend.played, [voiceA, voiceB1, voiceB2]);

    // While B speaks, mic goes ONLY to B, NEVER to A.
    backend.emitMic(_chunk(0.5));
    await pumpEventQueue();
    expect(micA, isEmpty);
    expect(micB, hasLength(1));
    micB.clear();

    // B finishes -> B receives idle{n: 2}, floor is free, mic flows to both again.
    backend.emitIdle();
    await pumpEventQueue();
    expect(sentB, [
      {'t': 'idle', 'n': 2},
    ]);
    expect(floor.activeSpeaker, isNull);
    expect(a.isPeerSpeaking, isFalse);
    expect(b.isPeerSpeaking, isFalse);

    backend.emitMic(_chunk(0.3));
    await pumpEventQueue();
    expect(micA, hasLength(1));
    expect(micB, hasLength(1));
  });

  test('strict FIFO across 3 Minervas, queued stop does not disturb active speaker, active stop advances', () async {
    final backend = _FakeAudioBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    addTearDown(() async {
      floor.dispose();
      await backend.close();
    });

    final idles = <String>[];
    for (final id in ['a', 'b', 'c']) {
      floor.register(id, onMic: (_) {}, onOutput: (_, _) {}, onIdle: () => idles.add(id));
      await floor.ensureStarted(id, 24000);
    }

    final ca = _chunk(0.1), cb = _chunk(0.2), cc = _chunk(0.3);
    floor.enqueueVoice('a', ca);
    floor.enqueueVoice('b', cb);
    floor.enqueueVoice('c', cc);
    await pumpEventQueue();
    expect(floor.activeSpeaker, 'a');
    expect(floor.queuedSpeakers, ['b', 'c']);
    expect(backend.played, [ca]);

    // Stopping queued B drops B without interrupting A, and sends idle to B alone.
    floor.stop('b');
    await pumpEventQueue();
    expect(floor.activeSpeaker, 'a');
    expect(floor.queuedSpeakers, ['c']);
    expect(idles, ['b']);
    expect(backend.stopCalls, 0);

    // Stopping active A stops playback, sends idle to A, and promotes C immediately.
    floor.stop('a');
    await pumpEventQueue();
    expect(idles, ['b', 'a']);
    expect(floor.activeSpeaker, 'c');
    expect(backend.played, [ca, cc]);

    backend.emitIdle();
    await pumpEventQueue();
    expect(idles, ['b', 'a', 'c']);
    expect(floor.activeSpeaker, isNull);
  });

  test('postSpeechGuard suppresses cross-talk briefly after speaker finishes when nobody is queued', () async {
    final backend = _FakeAudioBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: const Duration(milliseconds: 80));
    addTearDown(() async {
      floor.dispose();
      await backend.close();
    });

    var micA = 0, micB = 0;
    floor
      ..register('a', onMic: (_) => micA++, onOutput: (_, _) {}, onIdle: () {})
      ..register('b', onMic: (_) => micB++, onOutput: (_, _) {}, onIdle: () {});
    await floor.ensureStarted('a', 24000);
    await floor.ensureStarted('b', 24000);

    floor.enqueueVoice('a', _chunk(0.1));
    backend.emitIdle();
    await pumpEventQueue();

    // Immediately after A finishes, B is still shielded during the acoustic tail guard.
    expect(floor.activeSpeaker, isNull);
    expect(floor.isPeerSpeakingFor('b'), isTrue);
    backend.emitMic(_chunk(0.3));
    await pumpEventQueue();
    expect(micA, 1);
    expect(micB, 0);

    // Once the tail guard expires, B receives mic again.
    await Future<void>.delayed(const Duration(milliseconds: 110));
    expect(floor.isPeerSpeakingFor('b'), isFalse);
    backend.emitMic(_chunk(0.3));
    await pumpEventQueue();
    expect(micA, 2);
    expect(micB, 1);
  });

  test('switches playback sample rate cleanly when the next queued speaker uses a different rate', () async {
    final backend = _FakeAudioBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    addTearDown(() async {
      floor.dispose();
      await backend.close();
    });

    floor
      ..register('a', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {})
      ..register('b', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {});
    await floor.ensureStarted('a', 24000);
    await floor.ensureStarted('b', 44100);
    // Starting B while backend is already running does not interrupt at 24000.
    expect(backend.startedRates, [24000]);

    final ca = _chunk(0.1), cb = _chunk(0.2);
    floor.enqueueVoice('a', ca);
    floor.enqueueVoice('b', cb);
    await pumpEventQueue();
    expect(backend.played, [ca]);

    backend.emitIdle();
    await pumpEventQueue();
    expect(backend.startedRates, [24000, 44100]);
    expect(backend.played, [ca, cb]);
  });

  test('unregistering an active speaker releases the floor to the next queued Minerva', () async {
    final backend = _FakeAudioBackend();
    final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
    addTearDown(() async {
      floor.dispose();
      await backend.close();
    });

    floor
      ..register('a', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {})
      ..register('b', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {});
    await floor.ensureStarted('a', 24000);
    await floor.ensureStarted('b', 24000);

    final ca = _chunk(0.1), cb = _chunk(0.2);
    floor.enqueueVoice('a', ca);
    floor.enqueueVoice('b', cb);
    await pumpEventQueue();

    floor.unregister('a');
    await pumpEventQueue();
    expect(floor.activeSpeaker, 'b');
    expect(backend.played, [ca, cb]);
  });

  group('user-voice priority in multi-Minerva', () {
    test('defaults use 450 ms pre-roll and randomized 3–6 s post-interruption hold', () {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(backend: backend, random: math.Random(77));
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });
      expect(floor.preRollDuration, const Duration(milliseconds: 450));
      expect(floor.userHoldMin, const Duration(seconds: 3));
      expect(floor.userHoldMax, const Duration(seconds: 6));
      expect(floor.fixedUserHoldDuration, isNull);

      final samples = {for (var i = 0; i < 30; i++) floor.nextUserHoldDuration()};
      for (final d in samples) {
        expect(d.inMilliseconds, inInclusiveRange(3000, 6000));
      }
      expect(samples.length, greaterThan(10));
    });

    test('pre-check detects incoming speech before any Minerva starts playing and buffers TTS', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(
        backend: backend,
        postSpeechGuard: Duration.zero,
        userVoiceEndSilence: const Duration(milliseconds: 60),
      );
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      floor.register('a', onMic: (_) {}, onOutput: (_, _) {}, onIdle: () {});
      await floor.ensureStarted('a', 24000);

      // Someone is already speaking in the room while AudioFloor is idle (no active speaker yet).
      for (var i = 0; i < 3; i++) {
        backend.emitMic(_chunk(0.14, 512));
      }
      await pumpEventQueue();
      expect(floor.userSpeaking, isTrue);

      // Minerva A tries to start speaking: must NOT call backend.play while voice is active.
      final voiceA = _chunk(0.2);
      floor.enqueueVoice('a', voiceA);
      await pumpEventQueue();
      expect(backend.played, isEmpty, reason: 'must wait before starting TTS when someone is already talking');
      expect(floor.activeSpeaker, isNull);

      // Once incoming speech ends, buffered audio plays cleanly.
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(floor.userSpeaking, isFalse);
      expect(floor.activeSpeaker, 'a');
      expect(backend.played, [voiceA]);
    });

    test('A speaks -> user speaks over AEC -> A pauses immediately, B gets pre-roll + full phrase, A holds >= hold window', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(
        backend: backend,
        postSpeechGuard: Duration.zero,
        preRollDuration: const Duration(milliseconds: 450),
        userHoldDuration: const Duration(milliseconds: 180),
        userVoiceEndSilence: const Duration(milliseconds: 60),
      );
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, floor: floor, hostId: 'b', syncGlobalSettings: false);
      addTearDown(() {
        a.dispose();
        b.dispose();
      });

      final micA = <Float32List>[];
      final micB = <Float32List>[];
      a.onSendAudioForTest = (_, s) => micA.add(s);
      b.onSendAudioForTest = (_, s) => micB.add(s);
      a.handleMessage({'t': 'hello', 'rate': 24000});
      b.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();

      // A starts speaking.
      a.handleVoiceForTest(_chunk(0.11));
      await pumpEventQueue();
      expect(a.isSpeaking, isTrue);
      expect(b.isPeerSpeaking, isTrue);

      // Soft onset + speech frames (512 samples = 32 ms each; 3 speech frames = 96 ms onset).
      final f0 = _chunk(0.015, 512); // soft first consonant before RMS crosses open threshold
      final f1 = _chunk(0.12, 512);
      final f2 = _chunk(0.14, 512);
      final f3 = _chunk(0.15, 512); // triggers user-voice priority at 96 ms
      final f4 = _chunk(0.13, 512); // rest of the phrase

      backend.emitMic(f0);
      backend.emitMic(f1);
      backend.emitMic(f2);
      await pumpEventQueue();
      // Before onset completes, B has not received anything yet; A received f0..f2.
      expect(micA, [f0, f1, f2]);
      expect(micB, isEmpty);
      expect(backend.pauseCalls, 0);

      // Frame f3 completes onset: A pauses immediately, B receives the pre-roll [f0, f1, f2] + f3!
      backend.emitMic(f3);
      backend.emitMic(f4);
      await pumpEventQueue();

      expect(backend.pauseCalls, 1);
      expect(backend.isPaused, isTrue);
      expect(floor.userSpeaking, isTrue);
      expect(a.isSpeaking, isFalse);
      expect(b.isPeerSpeaking, isFalse);
      expect(micA, [f0, f1, f2, f3, f4], reason: 'A must receive each frame exactly once (no duplicates)');
      expect(micB, [f0, f1, f2, f3, f4], reason: 'B must receive pre-roll start of phrase + live frames');

      // User stops talking: endSilence elapses, then A must remain paused throughout userHoldDuration.
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(floor.userSpeaking, isFalse);
      expect(floor.isUserHolding, isTrue);
      expect(backend.isPaused, isTrue);
      expect(backend.resumeCalls, 0);

      // Still paused partway through the hold window.
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(backend.isPaused, isTrue);
      expect(backend.resumeCalls, 0);

      // User speaks again during the hold: restarts hold window so A stays quiet even longer.
      backend.emitMic(_chunk(0.12, 512));
      await pumpEventQueue();
      expect(floor.userSpeaking, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 140));
      expect(backend.isPaused, isTrue, reason: 'hold timer must restart after user speaks again');
      expect(backend.resumeCalls, 0);

      // After full silence + userHoldDuration elapses, A finally resumes.
      await Future<void>.delayed(const Duration(milliseconds: 180));
      expect(floor.isUserHolding, isFalse);
      expect(backend.isPaused, isFalse);
      expect(backend.resumeCalls, 1);
      expect(a.isSpeaking, isTrue);
    });

    test('quiet residual echo below threshold while A speaks never leaks mic to B', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(
        backend: backend,
        postSpeechGuard: Duration.zero,
        userVoiceThreshold: 0.03,
      );
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, floor: floor, hostId: 'b', syncGlobalSettings: false);
      addTearDown(() {
        a.dispose();
        b.dispose();
      });

      final micA = <Float32List>[];
      final micB = <Float32List>[];
      a.onSendAudioForTest = (_, s) => micA.add(s);
      b.onSendAudioForTest = (_, s) => micB.add(s);
      a.handleMessage({'t': 'hello', 'rate': 24000});
      b.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();

      a.handleVoiceForTest(_chunk(0.11));
      await pumpEventQueue();

      // 20 frames (640 ms) of low residual AEC echo: A gets them for desktop VAD, B stays shielded.
      for (var i = 0; i < 20; i++) {
        backend.emitMic(_chunk(0.01, 512));
      }
      await pumpEventQueue();
      expect(micA, hasLength(20));
      expect(micB, isEmpty);
      expect(backend.pauseCalls, 0);
      expect(a.isSpeaking, isTrue);
    });

    test('when user interrupts paused A and talks to B, B answers immediately without waiting behind A', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(
        backend: backend,
        postSpeechGuard: Duration.zero,
        userHoldDuration: const Duration(milliseconds: 200),
        userVoiceEndSilence: const Duration(milliseconds: 50),
      );
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, floor: floor, hostId: 'b', syncGlobalSettings: false);
      addTearDown(() {
        a.dispose();
        b.dispose();
      });

      final sentA = <Map<String, Object?>>[];
      final sentB = <Map<String, Object?>>[];
      a.onSendForTest = sentA.add;
      b.onSendForTest = sentB.add;
      a.handleMessage({'t': 'hello', 'rate': 24000});
      b.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();
      expect(sentA, isEmpty);
      expect(sentB, [{'t': 'mic_mute', 'on': true}]);
      sentA.clear();
      sentB.clear();

      // A is speaking; user interrupts A to talk to B.
      final voiceA1 = _chunk(0.11);
      a.handleVoiceForTest(voiceA1);
      await pumpEventQueue();
      for (var i = 0; i < 3; i++) {
        backend.emitMic(_chunk(0.14, 512));
      }
      await pumpEventQueue();
      expect(backend.isPaused, isTrue);
      // Desktop A also confirms pause (micMuted mode).
      a.handleMessage({'t': 'pause'});
      await pumpEventQueue();

      // User stops talking -> A is held for userHoldDuration, while B has an answer ready.
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(floor.userSpeaking, isFalse);
      expect(floor.isUserHolding, isTrue);

      final replyB = _chunk(0.22);
      b.handleVoiceForTest(replyB);
      await pumpEventQueue();
      // Paused A yields immediately to B without sending premature idle to A.
      expect(floor.activeSpeaker, 'b');
      expect(b.isSpeaking, isTrue);
      expect(backend.played, [voiceA1, replyB]);
      expect(sentA, isEmpty, reason: 'paused A must not receive premature idle while paused');

      // B finishes its answer -> B gets idle{n: 1}; A still stays quiet until its hold + resume.
      backend.emitIdle();
      await pumpEventQueue();
      expect(sentB, [
        {'t': 'idle', 'n': 1},
      ]);
      expect(floor.activeSpeaker, isNull);

      // Once hold expires and Desktop A sends resume + next chunk, A plays and finishes cleanly.
      await Future<void>.delayed(const Duration(milliseconds: 220));
      final voiceA2 = _chunk(0.12);
      a.handleMessage({'t': 'resume'});
      a.handleVoiceForTest(voiceA2);
      await pumpEventQueue();
      expect(floor.activeSpeaker, 'a');
      expect(backend.played, [voiceA1, replyB, voiceA2]);

      backend.emitIdle();
      await pumpEventQueue();
      expect(sentA.last, {'t': 'idle', 'n': 2});
    });

    test('desktop pause or stop{barge_in: true} flushes pre-roll to B even for soft speech and enforces hold', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(
        backend: backend,
        postSpeechGuard: const Duration(milliseconds: 250),
        preRollDuration: const Duration(milliseconds: 450),
        userHoldDuration: const Duration(milliseconds: 180),
        userVoiceEndSilence: const Duration(milliseconds: 50),
        userVoiceThreshold: 0.05,
      );
      addTearDown(() async {
        floor.dispose();
        await backend.close();
      });

      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, floor: floor, hostId: 'b', syncGlobalSettings: false);
      final c = RemoteAssistant(relay: 'wss://c.invalid', key: 'c' * 43, floor: floor, hostId: 'c', syncGlobalSettings: false);
      addTearDown(() {
        a.dispose();
        b.dispose();
        c.dispose();
      });

      final micB = <Float32List>[];
      b.onSendAudioForTest = (_, s) => micB.add(s);
      a.handleMessage({'t': 'hello', 'rate': 24000});
      b.handleMessage({'t': 'hello', 'rate': 24000});
      c.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();

      // A is speaking, C is queued behind A.
      final voiceA = _chunk(0.11);
      final voiceC = _chunk(0.31);
      a.handleVoiceForTest(voiceA);
      c.handleVoiceForTest(voiceC);
      await pumpEventQueue();
      expect(floor.activeSpeaker, 'a');
      expect(floor.queuedSpeakers, ['c']);

      // Soft user speech below local userVoiceThreshold (0.02 < 0.05): buffered in pre-roll.
      final soft1 = _chunk(0.02, 512);
      final soft2 = _chunk(0.02, 512);
      backend.emitMic(soft1);
      backend.emitMic(soft2);
      await pumpEventQueue();
      expect(micB, isEmpty);

      // Desktop A (micMuted) detects speech and sends pause -> pre-roll flushes to B!
      a.handleMessage({'t': 'pause'});
      await pumpEventQueue();
      expect(micB, [soft1, soft2]);
      expect(b.isPeerSpeaking, isFalse);

      // Live mic continues flowing to B while A is paused.
      final soft3 = _chunk(0.02, 512);
      backend.emitMic(soft3);
      await pumpEventQueue();
      expect(micB, [soft1, soft2, soft3]);

      // Even if Desktop A sends an early resume before userHoldDuration expires, A stays silent!
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(floor.isUserHolding, isTrue);
      a.handleMessage({'t': 'resume'});
      await pumpEventQueue();
      expect(backend.resumeCalls, 0, reason: 'floor hold must keep A quiet for full userHoldDuration');

      // Now test stop{barge_in: true}: A stops, C stays held until userHoldDuration expires, and
      // postSpeechGuard does NOT block B.
      micB.clear();
      a.handleMessage({'t': 'stop', 'barge_in': true});
      await pumpEventQueue();
      expect(floor.activeSpeaker, isNull, reason: 'queued C must stay held during user interruption');
      expect(b.isPeerSpeaking, isFalse, reason: 'postSpeechGuard must not block B after barge-in stop');
      final soft4 = _chunk(0.02, 512);
      backend.emitMic(soft4);
      await pumpEventQueue();
      expect(micB, [soft4]);

      // Once silence + userHoldDuration completes, queued C finally takes the floor.
      await Future<void>.delayed(const Duration(milliseconds: 260));
      expect(floor.activeSpeaker, 'c');
      expect(backend.played, [voiceA, voiceC]);
    });
  });

  group('Call interruptions and mic mute backend sync', () {
    test('syncs backend.setMicMuted when all connected Minervas mute, unmute, or disconnect', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      addTearDown(() async {
        a.dispose();
        floor.dispose();
        await backend.close();
      });

      a.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();
      expect(backend.micMuteCalls.last, isFalse);

      // User mutes mic -> backend immediately receives setMicMuted(true) to stop mic capture while keeping the call channel.
      a.toggleMicMute();
      await pumpEventQueue();
      expect(a.micMuted, isTrue);
      expect(backend.micMuteCalls.last, isTrue);

      // User unmutes mic -> backend receives setMicMuted(false).
      a.toggleMicMute();
      await pumpEventQueue();
      expect(a.micMuted, isFalse);
      expect(backend.micMuteCalls.last, isFalse);

      // Host disconnects -> no listening hosts remain -> backend receives setMicMuted(true).
      a.handleMessage({'t': 'peer', 'up': false});
      await pumpEventQueue();
      expect(backend.micMuteCalls.last, isTrue);
    });

    test('transient call interruption clears active/queued speakers without muting user preference', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      final b = RemoteAssistant(relay: 'wss://b.invalid', key: 'b' * 43, floor: floor, hostId: 'b', syncGlobalSettings: false);
      addTearDown(() async {
        a.dispose();
        b.dispose();
        floor.dispose();
        await backend.close();
      });

      final sentA = <Map<String, Object?>>[];
      final sentB = <Map<String, Object?>>[];
      a.onSendForTest = sentA.add;
      b.onSendForTest = sentB.add;

      a.handleMessage({'t': 'hello', 'rate': 24000});
      b.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();
      sentA.clear();
      sentB.clear();

      a.handleVoiceForTest(_chunk(0.2));
      b.handleVoiceForTest(_chunk(0.3));
      await pumpEventQueue();
      expect(floor.activeSpeaker, 'a');
      expect(floor.queuedSpeakers, ['b']);

      // Incoming call -> transient interruption clears both speakers and notifies desktop idle,
      // while leaving a.micMuted false so audio resumes automatically after the call.
      backend.emitInterruption(true, permanent: false);
      await pumpEventQueue();
      expect(floor.isInterrupted, isTrue);
      expect(floor.activeSpeaker, isNull);
      expect(floor.queuedSpeakers, isEmpty);
      expect(a.micMuted, isFalse);
      expect(sentA.any((m) => m['t'] == 'idle'), isTrue);
      expect(sentB.any((m) => m['t'] == 'idle'), isTrue);
      expect(sentA.any((m) => m['t'] == 'mic_mute'), isFalse);

      // Voice arriving during the call is dropped immediately (sending idle back).
      sentA.clear();
      a.handleVoiceForTest(_chunk(0.4));
      await pumpEventQueue();
      expect(floor.activeSpeaker, isNull);
      expect(sentA.any((m) => m['t'] == 'idle'), isTrue);

      // Call finishes -> floor resumes cleanly.
      backend.emitInterruption(false, permanent: false);
      await pumpEventQueue();
      expect(floor.isInterrupted, isFalse);
      expect(a.micMuted, isFalse);
    });

    test('permanent focus loss mutes active listener cleanly so UI and desktop stay coherent', () async {
      final backend = _FakeAudioBackend();
      final floor = AudioFloor(backend: backend, postSpeechGuard: Duration.zero);
      final a = RemoteAssistant(relay: 'wss://a.invalid', key: 'a' * 43, floor: floor, hostId: 'a');
      addTearDown(() async {
        a.dispose();
        floor.dispose();
        await backend.close();
      });

      final sentA = <Map<String, Object?>>[];
      a.onSendForTest = sentA.add;
      a.handleMessage({'t': 'hello', 'rate': 24000});
      await pumpEventQueue();
      sentA.clear();
      expect(a.micMuted, isFalse);

      // Permanent AUDIOFOCUS_LOSS -> mutes active listener and syncs mic_mute to desktop + backend.
      backend.emitInterruption(true, permanent: true);
      await pumpEventQueue();
      expect(floor.isInterrupted, isTrue);
      expect(a.micMuted, isTrue);
      expect(floor.listeningCount, 0);
      expect(sentA, [{'t': 'mic_mute', 'on': true}]);
      expect(backend.micMuteCalls.last, isTrue);
    });
  });
}
