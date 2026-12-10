import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/remote/audio_floor.dart';
import 'package:minerva/remote/remote_assistant.dart';

class _FakeAudioBackend implements AudioFloorBackend {
  final _mic = StreamController<Float32List>.broadcast();
  final _out = StreamController<(Float32List, int)>.broadcast();
  final _idle = StreamController<void>.broadcast();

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
  Stream<void> get idle => _idle.stream;

  @override
  Future<String> start({required int playRate}) async {
    startedRates.add(playRate);
    running = true;
    return 'fake $playRate Hz';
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

  Future<void> close() async {
    await _mic.close();
    await _out.close();
    await _idle.close();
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
}
